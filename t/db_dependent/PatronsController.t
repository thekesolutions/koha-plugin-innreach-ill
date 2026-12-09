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
use Test::Mojo;

use Koha::Cache::Memory::Lite;
use Koha::Database;
use Koha::DateUtils qw(dt_from_string);

use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

# Start the REST app first: it loads every plugin on the plugin path, and some
# (e.g. RapidoILL) open a new database connection when loaded. A schema or
# TestBuilder taken before that would hold the old connection, and the rows it
# creates inside the test transaction would be invisible to Koha::Objects.
my $t = Test::Mojo->new('Koha::REST::V1');

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $ill_reqs_class = 'Koha::ILL::Requests';

subtest 'verifypatron() nonLocalLoans tests' => sub {
    plan tests => 2;

    subtest 'nonLocalLoans with no ILL requests' => sub {
        plan tests => 3;

        $schema->storage->txn_begin;

        my $centralCode = 'd2ir';
        my $password    = 'thePassword123';
        my $user        = add_superlibrarian($password);
        my $userid      = $user->userid;

        my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
        my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
        my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

        my $plugin = t::lib::Mocks::INNReach->new(
            {
                library  => $library,
                category => $category,
                itemtype => $itemtype,
                config   => {
                    $centralCode => {
                        require_patron_auth => 'false',
                    }
                }
            }
        );

        my $patron = $builder->build_object(
            {
                class => 'Koha::Patrons',
                value => {
                    categorycode => $category->categorycode,
                    branchcode   => $library->branchcode,
                }
            }
        );

        my $params = {
            visiblePatronId  => $patron->cardnumber,
            patronAgencyCode => 'test2',
            patronName       => 'Test Patron',
        };

        $t->post_ok( "//$userid:$password\@/api/v1/contrib/innreach/v2/circ/verifypatron" =>
                { 'X-From-Code' => $centralCode } => json => $params )
            ->status_is(200)
            ->json_is( '/patronInfo/nonLocalLoans' => 0 );

        $schema->storage->txn_rollback;
    };

    subtest 'nonLocalLoans counts only borrowing statuses' => sub {
        plan tests => 3;

        $schema->storage->txn_begin;

        my $centralCode = 'd2ir';
        my $password    = 'thePassword123';
        my $user        = add_superlibrarian($password);
        my $userid      = $user->userid;

        my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
        my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
        my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

        my $plugin = t::lib::Mocks::INNReach->new(
            {
                library  => $library,
                category => $category,
                itemtype => $itemtype,
                config   => {
                    $centralCode => {
                        require_patron_auth => 'false',
                    }
                }
            }
        );

        my $patron = $builder->build_object(
            {
                class => 'Koha::Patrons',
                value => {
                    categorycode => $category->categorycode,
                    branchcode   => $library->branchcode,
                }
            }
        );

        # Borrowing statuses that should be counted
        my @counted_statuses =
            qw(B_ITEM_REQUESTED B_ITEM_SHIPPED B_ITEM_RECEIVED B_ITEM_RECALLED B_ITEM_CLAIMED_RETURNED);

        # Statuses that should NOT be counted
        my @ignored_statuses = qw(O_ITEM_REQUESTED O_ITEM_SHIPPED B_ITEM_RETURNED COMPLETED);

        for my $status ( @counted_statuses, @ignored_statuses ) {
            $builder->build_object(
                {
                    class => $ill_reqs_class,
                    value => {
                        backend           => 'INNReach',
                        status            => $status,
                        borrowernumber    => $patron->borrowernumber,
                        branchcode        => $library->branchcode,
                        biblio_id         => undef,
                        deleted_biblio_id => undef,
                        completed         => undef,
                        medium            => undef,
                        orderid           => undef,
                    }
                }
            );
        }

        my $params = {
            visiblePatronId  => $patron->cardnumber,
            patronAgencyCode => 'test2',
            patronName       => 'Test Patron',
        };

        $t->post_ok( "//$userid:$password\@/api/v1/contrib/innreach/v2/circ/verifypatron" =>
                { 'X-From-Code' => $centralCode } => json => $params )
            ->status_is(200)
            ->json_is( '/patronInfo/nonLocalLoans' => scalar @counted_statuses );

        $schema->storage->txn_rollback;
    };
};

subtest 'verifypatron() require_patron_auth tests' => sub {
    plan tests => 15;

    $schema->storage->txn_begin;

    my $centralCode = 'd2ir';
    my $password    = 'thePassword123';
    my $user        = add_superlibrarian($password);
    my $userid      = $user->userid;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => { $centralCode => { require_patron_auth => 'PLACEHOLDER' } },
        }
    );
    my $yaml = $plugin->retrieve_data('configuration');

    # Store the setting exactly as written in the YAML, so it goes through YAML::XS
    my $set_require_patron_auth = sub {
        my ($raw) = @_;
        my $config = $yaml;
        if ( defined $raw ) {
            $config =~ s/^(\s*require_patron_auth:).*$/$1 $raw/m;
        } else {
            $config =~ s/^\s*require_patron_auth:.*\n//m;
        }
        $plugin->store_data( { configuration => $config } );
    };

    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode => $category->categorycode,
                branchcode   => $library->branchcode,
                dateexpiry   => dt_from_string->add( years => 1 )->ymd,
                debarred     => undef,
            }
        }
    );
    $patron->set_password( { password => 'patronPass123', skip_validation => 1 } );

    my $verify = sub {
        my ($passcode) = @_;
        my $params = {
            visiblePatronId  => $patron->cardnumber,
            patronAgencyCode => 'test2',
            patronName       => 'Test Patron',
            ( defined $passcode ? ( passcode => $passcode ) : () ),
        };
        return $t->post_ok( "//$userid:$password\@/api/v1/contrib/innreach/v2/circ/verifypatron" =>
                { 'X-From-Code' => $centralCode } => json => $params )->tx->res;
    };

    # post_ok counts as a test on each request
    subtest 'Passcode required when enabled' => sub {
        plan tests => 2 * 5;

        foreach my $raw ( 'true', q{'true'} ) {
            $set_require_patron_auth->($raw);
            my $res = $verify->();
            is( $res->code, 403, "require_patron_auth: $raw, no passcode: 403" );
            is(
                $res->json->{reason}, 'Patron authentication required, passcode not supplied',
                "require_patron_auth: $raw, reason"
            );
            is( $verify->('patronPass123')->json->{status}, 'ok', "require_patron_auth: $raw, right passcode: ok" );
        }
    };

    subtest 'Wrong passcode rejected when enabled' => sub {
        plan tests => 3;

        $set_require_patron_auth->('true');
        my $res = $verify->('wrong');
        is( $res->json->{status}, 'error',                          'Status is error' );
        is( $res->json->{reason}, 'Patron authentication failure.', 'Authentication failure reported' );
    };

    foreach my $raw ( 'false', q{'false'}, undef ) {
        my $label = $raw // 'unset';
        subtest "Passcode not required with require_patron_auth: $label" => sub {
            plan tests => 4;

            $set_require_patron_auth->($raw);
            is( $verify->()->code,                  200,  'No passcode: 200' );
            is( $verify->('wrong')->json->{status}, 'ok', 'Passcode not checked' );
        };
    }

    is( Koha::Plugin::Com::Theke::INNReach::PatronsController::_config_flag(1),   1, '_config_flag(1) is true' );
    is( Koha::Plugin::Com::Theke::INNReach::PatronsController::_config_flag(q{}), 0, '_config_flag("") is false' );
    foreach my $raw ( 'True', 'yes', 'ON' ) {
        is(
            Koha::Plugin::Com::Theke::INNReach::PatronsController::_config_flag($raw), 1,
            "_config_flag('$raw') is true"
        );
    }
    foreach my $raw ( 'no', 'off', 'False', 'n', 'junk' ) {
        is(
            Koha::Plugin::Com::Theke::INNReach::PatronsController::_config_flag($raw), 0,
            "_config_flag('$raw') is false"
        );
    }

    $schema->storage->txn_rollback;
};

subtest 'verifypatron() hold-blocking flags tests' => sub {

    my @flags  = qw(restriction_blocks_holds expiration_blocks_holds debt_blocks_holds);
    my @values = ( 'true', q{'true'}, 'false', q{'false'}, undef );

    plan tests => scalar @flags * scalar @values;

    $schema->storage->txn_begin;

    my $centralCode = 'd2ir';
    my $password    = 'thePassword123';
    my $user        = add_superlibrarian($password);
    my $userid      = $user->userid;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => {
                $centralCode => {
                    require_patron_auth => 'false',
                    map { $_ => 'PLACEHOLDER' } @flags,
                }
            },
        }
    );
    my $yaml = $plugin->retrieve_data('configuration');

    # Store the flag exactly as written in the YAML, so it goes through YAML::XS.
    # The other flags are set to false, so only the one under test can block.
    my $set_flag = sub {
        my ( $flag, $raw ) = @_;
        my $config = $yaml;
        foreach my $other ( grep { $_ ne $flag } @flags ) {
            $config =~ s/^(\s*$other:).*$/$1 false/m;
        }
        if ( defined $raw ) {
            $config =~ s/^(\s*$flag:).*$/$1 $raw/m;
        } else {
            $config =~ s/^\s*$flag:.*\n//m;
        }
        $plugin->store_data( { configuration => $config } );
        Koha::Cache::Memory::Lite->flush();
    };

    my $build_patron = sub {
        my ($value) = @_;
        return $builder->build_object(
            {
                class => 'Koha::Patrons',
                value => {
                    categorycode => $category->categorycode,
                    branchcode   => $library->branchcode,
                    dateexpiry   => dt_from_string->add( years => 1 )->ymd,
                    debarred     => undef,
                    %{ $value // {} },
                }
            }
        );
    };

    my $indebted = $build_patron->();
    $indebted->account->add_debit( { amount => 150, type => 'MANUAL', interface => 'test' } );

    my %blocked = (
        restriction_blocks_holds => [ $build_patron->( { debarred => '9999-12-31' } ), 'The patron is restricted.' ],
        expiration_blocks_holds  => [
            $build_patron->( { dateexpiry => dt_from_string->subtract( days => 1 )->ymd } ),
            'The patron has expired.'
        ],
        debt_blocks_holds => [ $indebted, 'Patron debt reached the limit.' ],
    );

    foreach my $flag (@flags) {
        my ( $patron, $reason ) = @{ $blocked{$flag} };
        foreach my $raw (@values) {
            my $label  = $raw // 'unset (defaults to true)';
            my $blocks = ( !defined $raw || $raw =~ /true/ ) ? 1 : 0;

            subtest "$flag: $label" => sub {
                plan tests => 3;

                $set_flag->( $flag, $raw );
                my $res = $t->post_ok(
                    "//$userid:$password\@/api/v1/contrib/innreach/v2/circ/verifypatron" =>
                        { 'X-From-Code' => $centralCode } => json => {
                        visiblePatronId  => $patron->cardnumber,
                        patronAgencyCode => 'test2',
                        patronName       => 'Test Patron',
                        }
                )->tx->res;

                if ($blocks) {
                    is( $res->json->{status}, 'error', 'Request blocked' );
                    is( $res->json->{reason}, $reason, 'Reason reported' );
                } else {
                    is( $res->json->{status}, 'ok', 'Request allowed' );
                    is( $res->json->{reason}, q{},  'No reason' );
                }
            };
        }
    }

    $schema->storage->txn_rollback;
};

sub add_superlibrarian {
    my ($password) = @_;
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 1 }
        }
    );
    $password //= 'thePassword123';
    $patron->set_password( { password => $password, skip_validation => 1 } );
    $patron->discard_changes;
    return $patron;
}
