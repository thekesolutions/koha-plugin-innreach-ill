package Koha::Plugin::Com::Theke::INNReach::PatronsController;

# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# This program comes with ABSOLUTELY NO WARRANTY;

use Modern::Perl;

use Mojo::Base 'Mojolicious::Controller';

use C4::Auth qw(checkpw_hash);
use C4::Context;

use Koha::DateUtils qw(dt_from_string);
use Koha::Patrons;

use Koha::Plugin::Com::Theke::INNReach;

=head1 Koha::Plugin::Com::Theke::INNReach::PatronsController

A class implementing the controller methods for the patron-related endpoints

=head2 Class methods

=head3 verifypatron

Method that validates a patron's password. the I<visiblePatronId> parameter is used
to match the patron's B<cardnumber> and B<then> the B<userid> as a fallback.

=cut

sub verifypatron {
    my $c = shift->openapi->valid_input or return;

    my $body               = $c->req->json;
    my $patron_id          = $body->{visiblePatronId};
    my $patron_agency_code = $body->{patronAgencyCode};
    my $patronName         = $body->{patronName};
    my $passcode           = $body->{passcode} // undef;
    my $centralCode        = $c->req->headers->header('X-From-Code');

    my $configuration       = Koha::Plugin::Com::Theke::INNReach->new->configuration->{$centralCode};
    my $require_patron_auth = _config_flag( $configuration->{require_patron_auth} );

    if ( $require_patron_auth and !defined $passcode ) {
        return $c->render(
            status  => 403,
            openapi => {
                status => 'error',
                reason => 'Patron authentication required, passcode not supplied',
                errors => [],
            }
        );
    }

    unless (defined $patron_id
        and defined $patron_agency_code
        and defined $patronName )
    {
        # All fields are mandatory
        my @errors;
        push @errors, 'Missing visiblePatronId'  unless $patron_id;
        push @errors, 'Missing patronAgencyCode' unless $patron_agency_code;
        push @errors, 'Missing patronName'       unless $patronName;

        return $c->render(
            status  => 400,
            openapi => {
                status => 'error',
                reason => 'Invalid parameters',
                errors => \@errors,
            }
        );
    }

    my $patron;
    if ( defined $patron_id ) {
        $patron = Koha::Patrons->find( { cardnumber => $patron_id } );
        $patron = Koha::Patrons->find( { userid     => $patron_id } )
            unless $patron;
    }

    unless ($patron) {
        return $c->render(
            status  => 404,
            openapi => {
                status => 'error',
                reason => 'Patron not found',
                errors => []
            }
        );
    }

    my $borrowernumber = $patron->borrowernumber;
    my $pass_valid     = 1;

    if ($require_patron_auth) {
        $pass_valid = ( checkpw_hash( $passcode, $patron->password ) );
    }

    my $expiration_date = dt_from_string( $patron->dateexpiry );
    my $agency_code     = $configuration->{mainAgency};
    my $central_patron_type =
        ( exists $configuration->{local_to_central_patron_type}->{ $patron->categorycode } )
        ? $configuration->{local_to_central_patron_type}->{ $patron->categorycode }
        : 200;
    my $local_loans    = $patron->checkouts->count;
    my $dbh            = C4::Context->dbh;
    my $innreach_loans = $dbh->prepare(
        "SELECT count(illrequest_id) FROM illrequests
	    WHERE borrowernumber=?
	    AND status IN ('B_ITEM_REQUESTED','B_ITEM_SHIPPED','B_ITEM_RECEIVED','B_ITEM_RECALLED','B_ITEM_CLAIMED_RETURNED');
	    "
    );
    $innreach_loans->execute($borrowernumber);
    my $result          = $innreach_loans->fetchrow;
    my $non_local_loans = $result;                     # TODO: retrieve from INNReach table

    # Borrowed from SIP/Patron.pm
    my $fines_amount = ( $patron->account->balance > 0 ) ? $patron->account->balance : 0;
    my $debt_blocks_holds =
        ( defined $configuration->{debt_blocks_holds} and $configuration->{debt_blocks_holds} eq 'true' ) ? 1 : 0;
    my $max_debt_blocks_holds = $configuration->{max_debt_blocks_holds};

    my $max_fees = $max_debt_blocks_holds // C4::Context->preference('maxoutstanding') + 0;

    my $surname   = $patron->surname;
    my $firstname = $patron->firstname;

    my $THE_name = "";
    if ( defined $surname and $surname ne '' ) {
        $THE_name = $surname;
        if ( defined $firstname and $firstname ne '' ) {
            $THE_name .= ", $firstname";
        }
    } elsif ( defined $firstname and $firstname ne '' ) {
        $THE_name = $firstname;
    }

    # else { # no surname and no firstname
    #    $THE_name = "";
    #}

    my $patron_info = {
        patronId          => $patron->borrowernumber . "",
        patronExpireDate  => $expiration_date->epoch(),
        patronAgencyCode  => $agency_code,
        centralPatronType => $central_patron_type + 0,
        localLoans        => $local_loans,
        nonLocalLoans     => $non_local_loans,
        patronName        => $THE_name,
    };

    my @errors;

    push @errors, 'Patron authentication failure.' unless $pass_valid;

    if (    defined $configuration->{restriction_blocks_holds}
        and $configuration->{restriction_blocks_holds} eq 'true'
        and $patron->is_debarred )
    {
        push @errors, 'The patron is restricted.';
    }

    if (    defined $configuration->{expiration_blocks_holds}
        and $configuration->{expiration_blocks_holds} eq 'true'
        and $patron->is_expired )
    {
        push @errors, 'The patron has expired.';
    }

    if ( $debt_blocks_holds and $fines_amount > $max_fees ) {
        push @errors, 'Patron debt reached the limit.';
    }

    my $THE_status = 'ok';
    my $THE_reason = '';

    if ( scalar @errors > 0 ) {

        # There's something preventing circ, pick the first reason
        $THE_status = 'error';
        $THE_reason = $errors[0];
    }

    return $c->render(
        status  => 200,
        openapi => {
            status         => $THE_status,
            reason         => $THE_reason,
            errors         => \@errors,
            requestAllowed => ( $THE_status eq 'ok' ) ? Mojo::JSON->true : Mojo::JSON->false,
            patronInfo     => $patron_info
        }
    );
}

=head2 Internal methods

=head3 _config_flag

    my $enabled = _config_flag( $configuration->{some_flag} );

Returns 1 if the configuration flag is set, 0 otherwise. YAML::XS reads a plain
I<true> as 1 and I<false> as an empty string; other words (I<'true'>, I<yes>, I<off>...)
come as strings. Only 1, I<true>, I<yes> and I<on> (any case) enable a flag, so that
I<no>, I<off> or I<False> don't switch it on.

=cut

sub _config_flag {
    my ($value) = @_;

    return ( defined $value && $value =~ /^\s*(?:1|true|yes|on)\s*$/i ) ? 1 : 0;
}

1;
