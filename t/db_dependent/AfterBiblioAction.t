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
use Test::Warn;

use C4::Biblio qw(AddBiblio DelBiblio ModBiblio);
use Koha::Cache::Memory::Lite;
use Koha::Database;

use t::lib::Mocks::INNReach;
use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $central_server = 'd2ir';

# The hooks are called by Koha itself (C4::Biblio, Koha::Item), so these tests
# check the plugin reads the arguments the way the running Koha passes them.
# The mock's rules make items with ccode a or b contributable.

# Creates a plugin with contribution enabled and exclude_empty_biblios set to $raw
sub setup_plugin {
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
    $yaml =~ s/^(\s*exclude_empty_biblios:).*$/$1 $raw/m;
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

subtest 'after_biblio_action() create' => sub {
    plan tests => 2;

    $schema->storage->txn_begin;

    # With false, records without items are contributed, so creating one queues a task
    my ($plugin) = setup_plugin('false');
    my $record = $builder->build_sample_biblio->metadata->record;
    $record->delete_fields( $record->field('999') );
    clear_tasks($plugin);

    my $biblio_id;
    warnings_are { ($biblio_id) = AddBiblio( $record, q{} ) } [], 'No warnings';
    is_deeply( queued_tasks($plugin), ["create biblio $biblio_id"], 'The new record is queued for contribution' );

    $schema->storage->txn_rollback;
};

subtest 'after_biblio_action() modify' => sub {
    plan tests => 2;

    $schema->storage->txn_begin;

    my ( $plugin, $itemtype ) = setup_plugin('true');
    my $item   = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'a' } );
    my $biblio = $item->biblio;
    clear_tasks($plugin);

    warnings_are { ModBiblio( $biblio->metadata->record, $biblio->id, $biblio->frameworkcode ) } [], 'No warnings';
    is_deeply( queued_tasks($plugin), [ 'modify biblio ' . $biblio->id ], 'The record is queued for update' );

    $schema->storage->txn_rollback;
};

subtest 'after_biblio_action() delete' => sub {
    plan tests => 2;

    $schema->storage->txn_begin;

    my ($plugin) = setup_plugin('false');
    my $c = $plugin->contribution($central_server);

    my $biblio = $builder->build_sample_biblio;
    $c->mark_biblio_as_contributed( { biblio_id => $biblio->id } );
    clear_tasks($plugin);

    warnings_are { DelBiblio( $biblio->id ) } [], 'No warnings';
    is_deeply( queued_tasks($plugin), [ 'delete biblio ' . $biblio->id ], 'The record is queued for decontribution' );

    $schema->storage->txn_rollback;
};

subtest 'after_item_action() modify' => sub {
    plan tests => 1;

    $schema->storage->txn_begin;

    my ( $plugin, $itemtype ) = setup_plugin('true');
    my $item = $builder->build_sample_item( { itype => $itemtype->itemtype, ccode => 'a' } );
    clear_tasks($plugin);

    $item->ccode('b')->store;
    is_deeply( queued_tasks($plugin), [ 'modify item ' . $item->id ], 'The item is queued for update' );

    $schema->storage->txn_rollback;
};
