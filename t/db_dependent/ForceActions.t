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

use Test::More tests => 1;
use Test::MockModule;

use Koha::Cache::Memory::Lite;
use Koha::Database;

use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $ill_reqs_class =
    C4::Context->preference('Version') ge '24.050000'
    ? 'Koha::ILL::Requests'
    : 'Koha::Illrequests';

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );

subtest 'force_item_received() and force_item_in_transit() tests' => sub {

    plan tests => 11;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # dev_mode off: only skip_api_request keeps the central server from being called
    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => { d2ir => { dev_mode => 0 } },
        }
    );
    Koha::Cache::Memory::Lite->flush();

    my $plugin_mock = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_mock->mock( 'get_ua', sub { die "The central server must not be called\n" } );

    my $indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $indexer_mock->mock( 'index_records', sub { } );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item   = $builder->build_sample_item();
    my $req    = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'B_ITEM_SHIPPED',
                biblio_id         => $item->biblionumber,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $patron->branchcode,
            }
        }
    );
    $plugin->add_or_update_attributes(
        {
            request    => $req,
            attributes => { centralCode => 'd2ir', itemBarcode => $item->barcode, trackingId => '123456789' }
        }
    );

    # As ill-requests.pl does for op=cud-force_item_received
    my $result = $req->custom_capability( 'force_item_received', { illrequest_id => $req->id } );
    is( $result->{error},               0,                 'force_item_received: no error' );
    is( $result->{stage},               'commit',          'force_item_received: committed' );
    is( $result->{next},                'illview',         'force_item_received: back to the request' );
    is( $req->get_from_storage->status, 'B_ITEM_RECEIVED', 'force_item_received: request received' );

    $result = $req->custom_capability( 'force_item_in_transit', { illrequest_id => $req->id } );
    is( $result->{error},               0,                   'force_item_in_transit: no error' );
    is( $req->get_from_storage->status, 'B_ITEM_IN_TRANSIT', 'force_item_in_transit: request in transit' );

    # A request can't be forced back to an earlier status
    $result = $req->custom_capability( 'force_item_received', { illrequest_id => $req->id } );
    is( $result->{error}, 1, 'force_item_received on an in transit request: error' );
    is(
        $req->get_from_storage->status, 'B_ITEM_IN_TRANSIT',
        'force_item_received on an in transit request: unchanged'
    );

    # Errors are reported, with a template to render them
    $req->status('O_ITEM_REQUESTED')->store;
    $result = $req->custom_capability( 'force_item_received', { illrequest_id => $req->id } );
    is( $result->{error}, 1, 'Wrong status: error' );
    like( $result->{message},  qr/Status is not correct/,                    'Wrong status: reason' );
    like( $result->{template}, qr{intra-includes/force_item_received\.inc$}, 'Wrong status: error template' );

    $schema->storage->txn_rollback;
};
