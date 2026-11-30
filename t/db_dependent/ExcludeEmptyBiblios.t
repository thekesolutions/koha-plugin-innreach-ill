#!/usr/bin/perl

# This file is part of the INNReach plugin
#
# The INNReach plugin is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# The INNReach plugin is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with The INNReach plugin; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use Test::More tests => 4;

use Koha::Cache::Memory::Lite;
use Koha::Database;

use t::lib::Mocks::INNReach;
use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $central_server = 'd2ir';

# The mock's rules make items with ccode a or b contributable (c, d and e are not)

# Creates a plugin whose stored YAML has exclude_empty_biblios written as $raw
# (removed when undef), so the value goes through YAML::XS like in production
sub plugin_with_exclude_empty_biblios {
    my ($raw) = @_;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $ill_type = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution      => { exclude_empty_biblios => 'PLACEHOLDER' },
                    default_item_type => $ill_type->itemtype,
                }
            },
        }
    );

    my $yaml = $plugin->retrieve_data('configuration');
    if ( defined $raw ) {
        $yaml =~ s/^(\s*exclude_empty_biblios:).*$/$1 $raw/m;
    } else {
        $yaml =~ s/^\s*exclude_empty_biblios:.*\n//m;
    }
    $plugin->store_data( { configuration => $yaml } );

    # The hooks run on Koha's cached plugin instance, which would keep the previous configuration
    Koha::Cache::Memory::Lite->flush();

    return ( Koha::Plugin::Com::Theke::INNReach->new, $itemtype );
}

sub queued_tasks {
    my ($plugin) = @_;
    my $task_queue = $plugin->get_qualified_table_name('task_queue');
    return [
        map { "$_->{action} $_->{object_type} $_->{object_id}" } @{ C4::Context->dbh->selectall_arrayref(
                "SELECT action, object_type, object_id FROM $task_queue ORDER BY id",
                { Slice => {} }
            )
        }
    ];
}

sub clear_tasks {
    my ($plugin) = @_;
    my $task_queue = $plugin->get_qualified_table_name('task_queue');
    C4::Context->dbh->do("DELETE FROM $task_queue");
}

subtest 'exclude_empty_biblios() tests' => sub {
    plan tests => 11;

    $schema->storage->txn_begin;

    my %cases = (
        'True'     => [ 'True',     1 ],
        'yes'      => [ 'yes',      1 ],
        'no'       => [ 'no',       0 ],
        'off'      => [ 'off',      0 ],
        'False'    => [ 'False',    0 ],
        'unset'    => [ undef,      1 ],
        'true'     => [ 'true',     1 ],
        q{'true'}  => [ q{'true'},  1 ],
        'false'    => [ 'false',    0 ],
        q{'false'} => [ q{'false'}, 0 ],
        '0'        => [ '0',        0 ],
    );

    foreach my $label ( sort keys %cases ) {
        my ( $raw, $expected ) = @{ $cases{$label} };
        my ($plugin) = plugin_with_exclude_empty_biblios($raw);
        is( $plugin->contribution($central_server)->exclude_empty_biblios, $expected, "$label => $expected" );
    }

    $schema->storage->txn_rollback;
};

subtest 'should_biblio_be_contributed() tests' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    my ( $plugin, $itemtype ) = plugin_with_exclude_empty_biblios(undef);
    my $c = $plugin->contribution($central_server);

    my $empty             = $builder->build_sample_biblio;
    my $non_contributable = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'd' } )->biblio;
    my $contributable     = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'a' } )->biblio;

    ok( !$c->should_biblio_be_contributed( { biblio => $empty } ), 'Unset: record without items is not contributed' );
    ok(
        !$c->should_biblio_be_contributed( { biblio => $non_contributable } ),
        'Unset: record without contributable items is not contributed'
    );
    ok(
        $c->should_biblio_be_contributed( { biblio => $contributable } ),
        'Unset: record with contributable items is contributed'
    );

    $schema->storage->txn_rollback;
};

subtest 'after_item_action() item no longer contributable' => sub {
    plan tests => 5;

    $schema->storage->txn_begin;

    foreach my $case (
        [ 'unset, last contributable item',    undef,   1, 0, 1 ],
        [ 'true, last contributable item',     'true',  1, 0, 1 ],
        [ 'false, last contributable item',    'false', 1, 0, 0 ],
        [ 'unset, another contributable item', undef,   1, 1, 0 ],
        [ 'unset, record not contributed',     undef,   0, 0, 0 ],
        )
    {
        my ( $label, $raw, $bib_contributed, $other_item, $expect_bib_delete ) = @{$case};

        my ( $plugin, $itemtype ) = plugin_with_exclude_empty_biblios($raw);
        my $c = $plugin->contribution($central_server);

        my $item = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'a' } );
        $builder->build_sample_item(
            { biblionumber => $item->biblionumber, itype => $itemtype->itemtype, ccode => 'b' } )
            if $other_item;
        $c->mark_item_as_contributed( { item_id => $item->id } );
        $c->mark_biblio_as_contributed( { biblio_id => $item->biblionumber } ) if $bib_contributed;
        clear_tasks($plugin);

        # Fires the item hook: the item no longer matches the contribution rules
        $item->ccode('d')->store;

        my @expected = ( 'delete item ' . $item->id );
        push @expected, 'delete biblio ' . $item->biblionumber if $expect_bib_delete;
        is_deeply( queued_tasks($plugin), \@expected, $label );
    }

    $schema->storage->txn_rollback;
};

subtest 'after_item_action() item deleted' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    foreach my $case (
        [ 'unset, last contributable item deleted', undef,   1 ],
        [ 'true, last contributable item deleted',  'true',  1 ],
        [ 'false, last contributable item deleted', 'false', 0 ],
        )
    {
        my ( $label, $raw, $expect_bib_delete ) = @{$case};

        my ( $plugin, $itemtype ) = plugin_with_exclude_empty_biblios($raw);
        my $c = $plugin->contribution($central_server);

        my $item      = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'a' } );
        my $item_id   = $item->id;
        my $biblio_id = $item->biblionumber;
        $c->mark_item_as_contributed( { item_id => $item_id } );
        $c->mark_biblio_as_contributed( { biblio_id => $biblio_id } );
        clear_tasks($plugin);

        $item->delete;

        my @expected = ("delete item $item_id");
        push @expected, "delete biblio $biblio_id" if $expect_bib_delete;
        is_deeply( queued_tasks($plugin), \@expected, $label );
    }

    $schema->storage->txn_rollback;
};
