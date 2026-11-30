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

use Test::More tests => 6;
use Test::MockModule;
use Test::MockObject;
use Test::Exception;

use HTTP::Response;
use List::MoreUtils qw(any);
use Mojo::JSON      qw(encode_json);

use Koha::Database;
use Koha::DateUtils qw(dt_from_string);
use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $central_server = 'd2ir';

subtest 'filter_items_by_contributable() tests' => sub {
    plan tests => 8;

    $schema->storage->txn_begin;

    # Create test objects for plugin configuration
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # Create plugin with test configuration
    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype
        }
    );

    # Create test items with different ccodes
    my @item_ids;
    foreach my $ccode (qw(a b c d e f)) {
        my $item = $builder->build_sample_item( { ccode => $ccode, itype => $itemtype->itemtype } );
        push( @item_ids, $item->id );
    }

    my $items = Koha::Items->search( { itemnumber => \@item_ids } );
    is( $items->count, 6, 'Created 6 test items' );

    my $c = $plugin->contribution($central_server);

    # Test with contribution enabled (default in mock)
    my $filtered_items = $c->filter_items_by_contributable( { items => $items } );
    is( $filtered_items->count, 2, 'Contribution enabled returns 2 items' );

    # Verify the correct items are returned (a,b - included but not excluded)
    my @returned_ccodes = map { $_->ccode } $filtered_items->as_list;
    @returned_ccodes = sort @returned_ccodes;
    is_deeply(
        \@returned_ccodes,
        [ 'a', 'b' ],
        'Returns items with ccode a,b (included but not excluded)'
    );

    # Test with contribution disabled
    my $plugin_disabled = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 0,
                        included_items => { ccode => [ 'a', 'b', 'c' ] },
                        excluded_items => { ccode => [ 'c', 'd', 'e' ] },
                    }
                }
            }
        }
    );
    $c = $plugin_disabled->contribution($central_server);
    is(
        $c->filter_items_by_contributable( { items => $items } )->count,
        0, 'Contribution disabled returns empty resultset'
    );

    my $forced_items = $c->filter_items_by_contributable( { items => $items, force_enabled => 1 } );
    is(
        $forced_items->count, 2,
        'Force enabled returns 2 items (a,b after applying both rules)'
    );

    # Test with only included_items rule
    my $plugin_included = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 1,
                        included_items => { ccode => [ 'a', 'b', 'c' ] },
                        excluded_items => undef,                            # Remove excluded_items
                    }
                }
            }
        }
    );
    $c = $plugin_included->contribution($central_server);
    is(
        $c->filter_items_by_contributable( { items => $items } )->count,
        3, 'Only included_items rule returns 3 items (a,b,c)'
    );

    # Test with only excluded_items rule
    my $plugin_excluded = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 1,
                        included_items => undef,                            # Remove included_items
                        excluded_items => { ccode => [ 'c', 'd', 'e' ] },
                    }
                }
            }
        }
    );
    $c = $plugin_excluded->contribution($central_server);
    is(
        $c->filter_items_by_contributable( { items => $items } )->count,
        3, 'Only excluded_items rule returns 3 items (a,b,f)'
    );

    # Test with no rules
    my $plugin_no_rules = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 1,
                        included_items => undef,    # Remove included_items
                        excluded_items => undef,    # Remove excluded_items
                    }
                }
            }
        }
    );
    $c = $plugin_no_rules->contribution($central_server);
    is(
        $c->filter_items_by_contributable( { items => $items } )->count,
        6, 'No filtering rules returns all items'
    );

    $schema->storage->txn_rollback;
};

subtest 'get_deleted_contributed_items() tests' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    # Create test objects
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
        }
    );
    my $c = $plugin->contribution($central_server);

    # Test with no contributed items
    my $deleted_items = $c->get_deleted_contributed_items();
    is( scalar @$deleted_items, 0, 'Returns empty list when no contributed items exist' );

    # Create an item and mark it as contributed
    my $item                    = $builder->build_sample_item( { itype => $itemtype->itemtype } );
    my $contributed_items_table = $plugin->get_qualified_table_name('contributed_items');
    my $dbh                     = C4::Context->dbh;

    $dbh->do(
        "INSERT INTO $contributed_items_table (item_id, central_server) VALUES (?, ?)",
        undef, $item->itemnumber, $central_server
    );

    # Test with existing item
    $deleted_items = $c->get_deleted_contributed_items();
    is( scalar @$deleted_items, 0, 'Returns empty list when contributed item exists' );

    # Delete the item and test again
    my $item_id = $item->itemnumber;
    $item->delete;

    $deleted_items = $c->get_deleted_contributed_items();
    is( scalar @$deleted_items, 1, 'Returns 1 item when contributed item is deleted' );

    $schema->storage->txn_rollback;
};

subtest 'filter_items_by_to_be_decontributed() tests' => sub {
    plan tests => 7;

    $schema->storage->txn_begin;

    # Create test objects for plugin configuration
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # Create plugin with test configuration
    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype
        }
    );

    # Create test items and mark some as contributed
    my @item_ids;
    my @contributed_items;
    foreach my $ccode (qw(a b c d e f)) {
        my $item = $builder->build_object(
            {
                class => 'Koha::Items',
                value => { ccode => $ccode, itype => $itemtype->itemtype }
            }
        );
        push( @item_ids,          $item->id );
        push( @contributed_items, $item )
            if $ccode =~ /[abcde]/;    # Mark a,b,c,d,e as contributed
    }

    # Mock the contributed items
    my $mock_contribution = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach::Contribution');
    $mock_contribution->mock(
        'filter_items_by_contributed',
        sub {
            my ( $self, $params ) = @_;
            my $items           = $params->{items};
            my @contributed_ids = map { $_->id } @contributed_items;
            return $items->search( { itemnumber => \@contributed_ids } );
        }
    );

    my $items = Koha::Items->search( { itemnumber => \@item_ids } );
    is( $items->count, 6, 'Created 6 test items' );

    my $c = $plugin->contribution($central_server);

    # Test the main functionality - items that should be decontributed
    # These are contributed items that no longer match the contribution rules
    my $decontrib_items = $c->filter_items_by_to_be_decontributed( { items => $items } );
    is(
        $decontrib_items->count, 2,
        'Returns 2 items to be decontributed (d,e)'
    );

    # Verify the correct items are returned
    my @returned_ccodes = map { $_->ccode } $decontrib_items->as_list;
    @returned_ccodes = sort @returned_ccodes;
    is_deeply(
        \@returned_ccodes,
        [ 'd', 'e' ],
        'Returns items d,e (contributed but no longer matching rules)'
    );

    # Test with only included_items rule
    my $plugin_included = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 1,
                        included_items => { ccode => [ 'a', 'b' ] },
                        excluded_items => undef,                       # Remove excluded_items
                    }
                }
            }
        }
    );
    $c = $plugin_included->contribution($central_server);
    my $decontrib_included = $c->filter_items_by_to_be_decontributed( { items => $items } );
    is(
        $decontrib_included->count,
        3,
        'Only included_items: returns 3 items (c,d,e - not in included list)'
    );

    # Test with only excluded_items rule
    my $plugin_excluded = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $central_server => {
                    contribution => {
                        enabled        => 1,
                        included_items => undef,                       # Remove included_items
                        excluded_items => { ccode => [ 'd', 'e' ] },
                    }
                }
            }
        }
    );
    $c = $plugin_excluded->contribution($central_server);
    my $decontrib_excluded = $c->filter_items_by_to_be_decontributed( { items => $items } );
    is(
        $decontrib_excluded->count,
        2, 'Only excluded_items: returns 2 items (d,e - in excluded list)'
    );

    # Test parameter validation
    throws_ok {
        $c->filter_items_by_to_be_decontributed( {} );
    }
    'INNReach::Ill::MissingParameter', 'Throws exception when items missing';

    throws_ok {
        $c->filter_items_by_to_be_decontributed( { items => undef } );
    }
    'INNReach::Ill::MissingParameter', 'Throws exception when items is undef';

    $schema->storage->txn_rollback;
};

subtest 'item_to_iteminfo() tests' => sub {
    plan tests => 4;

    $schema->storage->txn_begin;

    # Create test objects for plugin configuration
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # Create plugin with test configuration
    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype
        }
    );

    my $c = $plugin->contribution($central_server);

    subtest 'Valid onloan date' => sub {
        plan tests => 2;

        my $item = $builder->build_sample_item(
            {
                onloan        => '2023-12-25',
                itype         => $itemtype->itemtype,
                homebranch    => $library->branchcode,
                holdingbranch => $library->branchcode
            }
        );
        my $iteminfo = $c->item_to_iteminfo( { item => $item } );

        ok( defined $iteminfo->{dueDateTime}, 'dueDateTime is set for valid onloan date' );
        is( $iteminfo->{dueDateTime}, dt_from_string('2023-12-25')->epoch, 'dueDateTime matches expected epoch' );
    };

    subtest 'Invalid onloan date 0000-00-00' => sub {
        plan tests => 1;

        my $item = $builder->build_sample_item(
            {
                itype         => $itemtype->itemtype,
                homebranch    => $library->branchcode,
                holdingbranch => $library->branchcode
            }
        );

        # Set the problematic date directly on the object to simulate the data issue
        $item->onloan('0000-00-00');

        my $iteminfo = $c->item_to_iteminfo( { item => $item } );

        is( $iteminfo->{dueDateTime}, undef, 'dueDateTime is undef for 0000-00-00 date' );
    };

    subtest 'Invalid onloan date format' => sub {
        plan tests => 1;

        my $item = $builder->build_sample_item(
            {
                itype         => $itemtype->itemtype,
                homebranch    => $library->branchcode,
                holdingbranch => $library->branchcode
            }
        );

        # Set the invalid date directly on the object to simulate the data issue
        $item->onloan('invalid-date');

        # Capture warnings
        my $warning;
        local $SIG{__WARN__} = sub { $warning = shift };

        my $iteminfo = $c->item_to_iteminfo( { item => $item } );

        is( $iteminfo->{dueDateTime}, undef, 'dueDateTime is undef for invalid date format' );
    };

    subtest 'No onloan date' => sub {
        plan tests => 1;

        my $item = $builder->build_sample_item(
            {
                onloan        => undef,
                itype         => $itemtype->itemtype,
                homebranch    => $library->branchcode,
                holdingbranch => $library->branchcode
            }
        );
        my $iteminfo = $c->item_to_iteminfo( { item => $item } );

        is( $iteminfo->{dueDateTime}, undef, 'dueDateTime is undef when onloan is null' );
    };

    $schema->storage->txn_rollback;
};

subtest 'filter_items_by_pending_contribution() tests' => sub {
    plan tests => 10;

    $schema->storage->txn_begin;

    my $library     = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category    = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $ill_itype   = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $book_itype  = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $dvd_itype   = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $other_itype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $ill_itype,
            config   => {
                $central_server => {
                    local_to_central_itype => {
                        $book_itype->itemtype => 201,
                        $dvd_itype->itemtype  => 202,
                    },
                    contribution => {
                        enabled        => 1,
                        included_items => undef,
                        excluded_items => { ccode => ['x'] },
                    },
                    default_item_type => $ill_itype->itemtype,
                }
            }
        }
    );

    my $build_item = sub {
        my ( $itype, $ccode ) = @_;
        return $builder->build_sample_item( { itype => $itype->itemtype, ccode => $ccode // 'a' } );
    };

    my $book             = $build_item->($book_itype);
    my $book_contributed = $build_item->($book_itype);
    my $book_excluded    = $build_item->( $book_itype, 'x' );
    my $dvd              = $build_item->($dvd_itype);
    my $ill_item         = $build_item->($ill_itype);
    my $unmapped         = $build_item->($other_itype);

    my $c = $plugin->contribution($central_server);
    $c->mark_item_as_contributed( { item_id => $book_contributed->id } );

    my $all_items = Koha::Items->search(
        { itemnumber => [ map { $_->id } $book, $book_contributed, $book_excluded, $dvd, $ill_item, $unmapped ] } );

    my @ids = sort { $a <=> $b }
        $c->filter_items_by_pending_contribution( { items => $all_items } )->get_column('itemnumber');
    is_deeply(
        \@ids, [ sort { $a <=> $b } $book->id, $dvd->id ],
        'Only mapped, contributable, not yet contributed items are returned'
    );

    @ids = $c->filter_items_by_pending_contribution( { items => $all_items, itypes => [ $dvd_itype->itemtype ] } )
        ->get_column('itemnumber');
    is_deeply( \@ids, [ $dvd->id ], 'itypes limits the result' );

    is(
        $c->filter_items_by_pending_contribution( { items => $all_items, itypes => [ $other_itype->itemtype ] } )
            ->count,
        0, 'Unmapped item types requested explicitly are ignored'
    );

    is(
        $c->filter_items_by_pending_contribution( { items => $all_items, itypes => [ $ill_itype->itemtype ] } )->count,
        0, 'default_item_type items are never returned'
    );

    # Contribution status for another central server doesn't count
    my $contributed_items = $plugin->get_qualified_table_name('contributed_items');
    C4::Context->dbh->do(
        "INSERT INTO $contributed_items (item_id, central_server) VALUES (?, ?)", undef, $dvd->id,
        'other_server'
    );
    is(
        $c->filter_items_by_pending_contribution( { items => $all_items, itypes => [ $dvd_itype->itemtype ] } )->count,
        1, 'Items contributed to a different central server are still pending'
    );

    # The effective item type decides, as contribution maps it
    my $set_types = sub {
        my ( $item, $item_itype, $record_itype ) = @_;
        $schema->resultset('Item')->find( $item->id )->update( { itype => $item_itype } );
        $schema->resultset('Biblioitem')->find( $item->biblioitemnumber )->update( { itemtype => $record_itype } );
    };
    my $record_level   = $build_item->($other_itype);
    my $item_overrides = $build_item->($other_itype);
    $set_types->( $record_level,   undef,                  $dvd_itype->itemtype );
    $set_types->( $item_overrides, $other_itype->itemtype, $dvd_itype->itemtype );
    my $pending = sub {
        my %ids =
            map { $_ => 1 }
            $c->filter_items_by_pending_contribution(
            { items => Koha::Items->search( { itemnumber => [ $record_level->id, $item_overrides->id ] } ) } )
            ->get_column('itemnumber');
        return [ map { $ids{ $_->id } ? 1 : 0 } $record_level, $item_overrides ];
    };

    t::lib::Mocks::mock_preference( 'item-level_itypes', 1 );
    is_deeply( $pending->(), [ 1, 0 ], 'item-level_itypes: the record type is used when the item has none' );
    t::lib::Mocks::mock_preference( 'item-level_itypes', 0 );
    is_deeply( $pending->(), [ 1, 1 ], 'Record-level item types: the record type decides' );
    t::lib::Mocks::mock_preference( 'item-level_itypes', 1 );

    is(
        $c->filter_items_by_pending_contribution( { items => $all_items, itypes => [ $dvd_itype->itemtype ] } )->count,
        1, 'Unchanged for items with their own item type'
    );

    my $disabled_plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $ill_itype,
            config   => {
                $central_server => {
                    local_to_central_itype => { $book_itype->itemtype => 201 },
                    contribution           => { enabled               => 0 },
                }
            }
        }
    );
    is(
        $disabled_plugin->contribution($central_server)
            ->filter_items_by_pending_contribution( { items => $all_items } )
            ->count,
        0, 'Nothing is pending when contribution is disabled'
    );

    throws_ok { $c->filter_items_by_pending_contribution( {} ) }
    'INNReach::Ill::MissingParameter', 'items param is mandatory';

    $schema->storage->txn_rollback;
};

subtest 'contribute_batch_items() tests' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    my $library        = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category       = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $ill_itype      = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $mapped_itype   = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $unmapped_itype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $ill_itype,
            config   => {
                $central_server => {
                    local_to_central_itype => { $mapped_itype->itemtype => 201 },
                }
            }
        }
    );

    my @sent;

    my $ua = Test::MockObject->new;
    $ua->mock(
        'post_request',
        sub {
            my ( $self, $args ) = @_;
            push @sent, $args->{data}->{itemInfo};
            my $response = HTTP::Response->new(200);
            $response->content( encode_json( { status => 'ok' } ) );
            return $response;
        }
    );

    my $plugin_module = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_module->mock( 'get_ua',        sub { return $ua } );
    $plugin_module->mock( 'innreach_warn', sub { } );

    my $contribution_module = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach::Contribution');
    $contribution_module->mock( 'is_bib_contributed', sub { return 1 } );

    my $c = $plugin->contribution($central_server);

    my $build_item = sub {
        my ( $biblio, $itype ) = @_;
        return $builder->build_sample_item(
            {
                biblionumber  => $biblio->id,
                itype         => $itype->itemtype,
                homebranch    => $library->branchcode,
                holdingbranch => $library->branchcode,
            }
        );
    };

    subtest 'Unmapped items are skipped, the rest are contributed' => sub {
        plan tests => 5;

        @sent = ();

        my $biblio   = $builder->build_sample_biblio;
        my $mapped   = $build_item->( $biblio, $mapped_itype );
        my $unmapped = $build_item->( $biblio, $unmapped_itype );

        my $result = $c->contribute_batch_items(
            {
                biblio_id => $biblio->id,
                items     => Koha::Items->search( { itemnumber => [ $mapped->id, $unmapped->id ] } ),
            }
        );

        ok( !$result, 'No error returned' );
        is( scalar @sent,            1,           'One request sent' );
        is( scalar @{ $sent[0] },    1,           'Only one item sent' );
        is( $sent[0]->[0]->{itemId}, $mapped->id, 'The mapped item was sent' );
        is_deeply(
            [ $c->filter_items_by_contributed( { items => $biblio->items } )->get_column('itemnumber') ],
            [ $mapped->id ], 'Only the sent item is marked as contributed'
        );
    };

    subtest 'All items unmapped throws' => sub {
        plan tests => 2;

        @sent = ();

        my $biblio   = $builder->build_sample_biblio;
        my $unmapped = $build_item->( $biblio, $unmapped_itype );

        throws_ok {
            $c->contribute_batch_items(
                {
                    biblio_id => $biblio->id,
                    items     => Koha::Items->search( { itemnumber => $unmapped->id } ),
                }
            );
        }
        'INNReach::Ill::MissingMapping', 'MissingMapping is thrown when no item can be sent';

        is( scalar @sent, 0, 'No request sent' );
    };

    subtest 'Missing branch mapping message' => sub {
        plan tests => 1;

        my $other_library = $builder->build_object( { class => 'Koha::Libraries' } );
        my $item          = $builder->build_sample_item(
            {
                itype         => $mapped_itype->itemtype,
                homebranch    => $other_library->branchcode,
                holdingbranch => $other_library->branchcode,
            }
        );

        throws_ok { $c->item_to_iteminfo( { item => $item } ) }
        qr/missing mapping for branch \(\Q@{[ $other_library->branchcode ]}\E\)\. NOTE: using home library/,
            'Message names the branch and the library used';
    };

    $schema->storage->txn_rollback;
};
