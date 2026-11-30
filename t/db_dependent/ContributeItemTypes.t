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

use Test::More tests => 3;
use Test::Exception;

use Koha::BackgroundJobs;
use Koha::Database;
use Koha::Items;

use t::lib::Mocks;
use t::lib::Mocks::INNReach;
use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $central_server = 'd2ir';

subtest 'new_item_type_mappings() tests' => sub {
    plan tests => 5;

    my $plugin = Koha::Plugin::Com::Theke::INNReach->new;

    my $old = { d2ir => { local_to_central_itype => { BK => 200 } } };

    is_deeply(
        $plugin->new_item_type_mappings(
            { old => $old, new => { d2ir => { local_to_central_itype => { BK => 200, DVD => 201, CD => 202 } } } }
        ),
        { d2ir => [ 'CD', 'DVD' ] },
        'Added mappings are returned, sorted'
    );

    is_deeply(
        $plugin->new_item_type_mappings( { old => $old, new => $old } ),
        {}, 'No changes, nothing returned'
    );

    is_deeply(
        $plugin->new_item_type_mappings(
            { old => $old, new => { d2ir => { local_to_central_itype => { BK => 200, DVD => undef } } } }
        ),
        {},
        'Mappings with an empty value are not considered mapped'
    );

    is_deeply(
        $plugin->new_item_type_mappings(
            {
                old => $old,
                new => {
                    d2ir               => { local_to_central_itype => { BK => 200 } },
                    other              => { local_to_central_itype => { BK => 300 } },
                    default_item_types => ['ILL'],
                }
            }
        ),
        { other => ['BK'] },
        'A new central server has all its mappings reported, other keys are ignored'
    );

    is_deeply(
        $plugin->new_item_type_mappings(
            { old => undef, new => { d2ir => { local_to_central_itype => { BK => 200 } } } }
        ),
        { d2ir => ['BK'] },
        'Missing old configuration means everything is new'
    );
};

subtest 'pending_contributions_for_new_itypes() tests' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    my $library    = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category   = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $ill_itype  = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $book_itype = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $dvd_itype  = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $config = {
        $central_server => {
            local_to_central_itype => {
                $book_itype->itemtype => 201,
                $dvd_itype->itemtype  => 202,
            },
            contribution => {
                enabled        => 1,
                included_items => undef,
                excluded_items => undef,
            },
            default_item_type => $ill_itype->itemtype,
        }
    };

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $ill_itype,
            config   => $config,
        }
    );

    $builder->build_sample_item( { itype => $book_itype->itemtype } );
    $builder->build_sample_item( { itype => $dvd_itype->itemtype } ) for 1 .. 2;

    my $stored = $plugin->configuration;

    # Pretend only the book itype was mapped before
    my $old = { $central_server => { local_to_central_itype => { $book_itype->itemtype => 201 } } };

    is_deeply(
        $plugin->pending_contributions_for_new_itypes( { old => $old } ),
        [ { central_server => $central_server, itypes => [ $dvd_itype->itemtype ], count => 2 } ],
        'Pending items for the newly mapped item type are counted'
    );

    is_deeply(
        $plugin->pending_contributions_for_new_itypes( { old => $stored } ),
        [], 'Nothing reported when no mappings were added'
    );

    $old =
        { $central_server =>
            { local_to_central_itype => { %{ $stored->{$central_server}->{local_to_central_itype} } } } };
    delete $old->{$central_server}->{local_to_central_itype}->{ $book_itype->itemtype };
    Koha::Items->search( { itype => $book_itype->itemtype } )->delete;

    is_deeply(
        $plugin->pending_contributions_for_new_itypes( { old => $old } ),
        [], 'Nothing reported when the new item types have no pending items'
    );

    $schema->storage->txn_rollback;
};

subtest 'INNReach::BackgroundJobs::ContributeItemTypes tests' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    t::lib::Mocks::mock_preference( 'JobsNotificationMethod', 'polling' );

    my $library    = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category   = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $ill_itype  = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $dvd_itype  = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $book_itype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $ill_itype,
            config   => {
                $central_server => {
                    local_to_central_itype => {
                        $dvd_itype->itemtype  => 202,
                        $book_itype->itemtype => 201,
                    },
                    contribution => {
                        enabled        => 1,
                        included_items => undef,
                        excluded_items => undef,
                    },
                    default_item_type => $ill_itype->itemtype,
                }
            }
        }
    );

    my $task_queue = $plugin->get_qualified_table_name('task_queue');
    my $dbh        = C4::Context->dbh;
    $dbh->do("DELETE FROM $task_queue");

    subtest 'enqueue() tests' => sub {
        plan tests => 2;

        throws_ok { INNReach::BackgroundJobs::ContributeItemTypes->new->enqueue( { itypes => ['BK'] } ) }
        'INNReach::Ill::MissingParameter', 'central_server is mandatory';

        throws_ok {
            INNReach::BackgroundJobs::ContributeItemTypes->new->enqueue(
                { central_server => $central_server, itypes => [] } );
        }
        'INNReach::Ill::MissingParameter', 'itypes is mandatory';
    };

    subtest 'process() tests' => sub {
        plan tests => 5;

        my $dvd_1 = $builder->build_sample_item( { itype => $dvd_itype->itemtype } );
        my $dvd_2 = $builder->build_sample_item( { itype => $dvd_itype->itemtype } );
        my $book  = $builder->build_sample_item( { itype => $book_itype->itemtype } );

        # Building items fires the item hooks, which queue tasks of their own
        $dbh->do("DELETE FROM $task_queue");

        my $job_id = INNReach::BackgroundJobs::ContributeItemTypes->new->enqueue(
            { central_server => $central_server, itypes => [ $dvd_itype->itemtype ] } );
        my $job = Koha::BackgroundJobs->find($job_id);

        $job->process( { job_id => $job_id, central_server => $central_server, itypes => [ $dvd_itype->itemtype ] } );
        $job->discard_changes;

        is( $job->status,                           'finished', 'Job finished' );
        is( $job->size,                             2,          'Job size is the number of pending items' );
        is( $job->decoded_data->{report}->{queued}, 2,          'Report says 2 items were queued' );

        my $tasks = $dbh->selectall_arrayref(
            "SELECT object_id, object_type, action, central_server, status FROM $task_queue ORDER BY object_id",
            { Slice => {} }
        );

        is_deeply(
            $tasks,
            [
                map {
                    {
                        object_id      => $_,
                        object_type    => 'item',
                        action         => 'create',
                        central_server => $central_server,
                        status         => 'queued',
                    }
                } sort { $a <=> $b } ( $dvd_1->id, $dvd_2->id )
            ],
            'A contribution task is queued for each pending item of the requested item type'
        );

        ok( !( grep { $_->{object_id} == $book->id } @{$tasks} ), 'Items of other item types are not queued' );
    };

    subtest 'process() with nothing pending' => sub {
        plan tests => 2;

        my $job_id = INNReach::BackgroundJobs::ContributeItemTypes->new->enqueue(
            { central_server => $central_server, itypes => [ $book_itype->itemtype ] } );
        my $job = Koha::BackgroundJobs->find($job_id);

        Koha::Items->search( { itype => $book_itype->itemtype } )->delete;

        # Deleting items fires the item hooks, which queue tasks of their own
        $dbh->do("DELETE FROM $task_queue");

        $job->process( { job_id => $job_id, central_server => $central_server, itypes => [ $book_itype->itemtype ] } );
        $job->discard_changes;

        is( $job->status, 'finished',                                     'Job finishes even with nothing to do' );
        is( $dbh->selectrow_array("SELECT COUNT(*) FROM $task_queue"), 0, 'No tasks queued' );
    };

    $schema->storage->txn_rollback;
};
