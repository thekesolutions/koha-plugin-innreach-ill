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

use Test::More tests => 2;
use Test::MockModule;
use Test::MockObject;

use CGI;

use C4::Context;
use Koha::Database;

use t::lib::Mocks::INNReach;
use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

sub new_plugin {
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    return t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $builder->build_object( { class => 'Koha::ItemTypes' } ),
            config   => {
                other => {
                    partners_library_id => $library->branchcode,
                    partners_category   => $category->categorycode,
                }
            },
        }
    );
}

# Start from an empty agency_to_patron, whatever t/bootstrap.pl or a sync left there
sub clear_agencies {
    my ($plugin) = @_;
    C4::Context->dbh->do( 'DELETE FROM ' . $plugin->get_qualified_table_name('agency_to_patron') );
}

sub add_agency {
    my ( $plugin, $central_server, $local_server, $agency_id ) = @_;
    return $plugin->generate_patron_for_agency(
        {
            central_server => $central_server,
            local_server   => $local_server,
            agency_id      => $agency_id,
            description    => "Agency $agency_id",
        }
    );
}

subtest 'agencies() tests' => sub {

    plan tests => 4;

    $schema->storage->txn_begin;

    my $plugin = new_plugin();
    clear_agencies($plugin);

    my $agcy_b = add_agency( $plugin, 'd2ir',  'koha2', 'agcyb' );
    my $agcy_a = add_agency( $plugin, 'd2ir',  'koha1', 'agcya' );
    my $agcy_c = add_agency( $plugin, 'd2ir',  'koha1', 'agcyc' );
    my $other  = add_agency( $plugin, 'other', 'koha1', 'agcyz' );

    # A mapping left behind by a deleted patron
    my $gone_id = $agcy_c->borrowernumber;
    $agcy_c->delete;

    my $agencies = $plugin->agencies( { central_server => 'd2ir' } );

    is_deeply(
        [ map { [ $_->{local_server}, $_->{agency_id}, $_->{patron_id} ] } @{$agencies} ],
        [
            [ 'koha1', 'agcya', $agcy_a->borrowernumber ],
            [ 'koha1', 'agcyc', $gone_id ],
            [ 'koha2', 'agcyb', $agcy_b->borrowernumber ],
        ],
        'Only the central server agencies, sorted by local server and agency code'
    );
    is( $agencies->[0]->{patron}->cardnumber, $agcy_a->cardnumber, 'The patron the agency maps to is returned' );
    is( $agencies->[1]->{patron},             undef,               'No patron when it no longer exists' );

    is_deeply( $plugin->agencies( { central_server => 'nope' } ), [], 'No agencies for an unknown central server' );

    $schema->storage->txn_rollback;
};

subtest 'configure() sync_agencies tests' => sub {

    plan tests => 12;

    $schema->storage->txn_begin;

    my $plugin = new_plugin();
    clear_agencies($plugin);
    my $patron = add_agency( $plugin, 'd2ir', 'koha1', 'agcya' );

    my %template_params;
    my $template = Test::MockObject->new;
    $template->mock( 'param',  sub { my ( $self, %p ) = @_; %template_params = ( %template_params, %p ) } );
    $template->mock( 'output', sub { q{} } );

    my $synced;
    my $plugin_module = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_module->mock( 'get_template', sub { $template } );
    $plugin_module->mock( 'output_html',  sub { } );
    $plugin_module->mock(
        'sync_agencies',
        sub {
            my ( $self, $central_server ) = @_;
            $synced = $central_server;
            return {
                koha1 => { agcya => { status => 'updated' }, agcyb => { status => 'created' } },
                koha2 => { agcyc => { status => 'created' } },
            };
        }
    );

    my $configure = sub {
        my ($params) = @_;
        %template_params = ();
        $plugin->{cgi} = CGI->new($params);
        $plugin->configure;
    };

    $configure->( {} );
    is_deeply(
        [ sort keys %{ $template_params{agencies} } ], [ 'd2ir', 'other' ],
        'The agencies of every central server are passed'
    );
    is( $template_params{agencies}->{d2ir}->[0]->{patron}->id, $patron->id, 'With the patron they map to' );
    is( $synced,                                               undef,       'Nothing synced without the op' );
    is( $template_params{agencies_tab},                        undef,       'And the first tab is shown' );

    $configure->( { op => 'cud-sync_agencies', central_server => 'd2ir' } );
    is( $synced,                        'd2ir', 'The requested central server is synced' );
    is( $template_params{agencies_tab}, 'd2ir', 'And its agencies tab is shown' );
    is_deeply(
        $template_params{agencies_synced}, { central_server => 'd2ir', created => 2, updated => 1 },
        'The created and updated agencies are counted'
    );

    $synced = undef;
    $configure->( { op => 'cud-sync_agencies', central_server => 'unknown' } );
    is( $synced, undef, 'An unknown central server is not synced' );
    is_deeply(
        $template_params{errors}->[0], { code => 'sync_agencies_invalid_central_server', value => 'unknown' },
        'And the problem is reported'
    );

    $plugin_module->mock( 'sync_agencies', sub { die "Problem fetching the agencies list" } );
    $configure->( { op => 'cud-sync_agencies', central_server => 'd2ir' } );
    is( $template_params{agencies_synced}, undef,  'No sync summary when the sync fails' );
    is( $template_params{agencies_tab},    'd2ir', 'The agencies tab is shown again' );
    is_deeply(
        $template_params{errors}->[0],
        { code => 'sync_agencies_failed', central_server => 'd2ir', value => 'Problem fetching the agencies list' },
        'The failure is reported, without where it was thrown'
    );

    $schema->storage->txn_rollback;
};
