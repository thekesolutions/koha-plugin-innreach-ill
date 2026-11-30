package INNReach::Commands::BorrowingSite;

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

use C4::Biblio qw(DelBiblio);

use Koha::Biblios;
use Koha::Checkouts;
use Koha::Database;
use Koha::Items;

use base qw(INNReach::Commands::Base);

=head1 INNReach::Commands::BorrowingSite

A class implementing methods for sending borrowing site's messages
to INN-Reach central servers

=head1 API

=head2 Class methods


=head3 item_received

    $command->item_received( $ill_request, [ { skip_api_request => 1 } ] );

Given a I<Koha::ILL::Request> object, notifies the item has been received

=cut

sub item_received {
    my ( $self, $request, $options ) = @_;

    INNReach::Ill::InconsistentStatus->throw( "Status is not correct: " . $request->status )
        unless $request->status =~ m/^B/;    # needs to be borrowing site flow

    my $attributes = $request->extended_attributes;

    my $trackingId  = $attributes->find( { type => 'trackingId' } )->value;
    my $centralCode = $attributes->find( { type => 'centralCode' } )->value;

    Koha::Database->schema->storage->txn_do(
        sub {

            # skip actual INN-Reach interactions in dev_mode
            if ( !$self->{configuration}->{$centralCode}->{dev_mode} && !$options->{skip_api_request} ) {

                my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                    {
                        endpoint    => "/innreach/v2/circ/itemreceived/$trackingId/$centralCode",
                        centralCode => $centralCode,
                    }
                );

                unless ( $response->is_success ) {

                    # Auto-recover: central rejected because it already moved past this state
                    # (e.g. due to a Koha transaction rollback that lost the local status update).
                    # If ITEM RECEIVED is not in the allowed list, central already processed it.
                    my $allowed = $response->headers->header('X-IR-Allowed-Circulation') // '';
                    if ( $allowed && $allowed !~ /ITEM RECEIVED/i ) {
                        warn sprintf(
                            "[innreach] [ill_req=%s]\titem_received rejected by central (stale state), marking received locally. Allowed: %s",
                            $request->id, $allowed
                        );
                    } else {
                        INNReach::Ill::RequestFailed->throw(
                            method   => 'item_received',
                            response => $response
                        );
                    }
                }
            }

            $request->status('B_ITEM_RECEIVED')->store;
        }
    );

    return $self;
}

=head3 cancel_request

    $command->cancel_request( $req, [ { skip_api_request => 1 } ]  );

Given a I<Koha::ILL::Request> object, notifies the request has been cancelled.

=cut

sub cancel_request {
    my ( $self, $req, $options ) = @_;

    Koha::Database->schema->storage->txn_do(
        sub {
            my $attrs = $req->extended_attributes;

            my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
            my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

            # skip actual INN-Reach interactions in dev_mode
            if ( !$self->{configuration}->{$centralCode}->{dev_mode} && !$options->{skip_api_request} ) {
                my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                    {
                        endpoint    => "/innreach/v2/circ/cancelitemhold/$trackingId/$centralCode",
                        centralCode => $centralCode,
                    }
                );

                INNReach::Ill::RequestFailed->throw( method => 'cancel_request', response => $response )
                    unless $response->is_success;
            }

            $req->status('B_ITEM_CANCELLED_BY_US')->store;
            $req->send_patron_notice('ILL_REQUEST_UNAVAIL');
        }
    );

    return $self;
}

=head3 item_in_transit

    $command->item_in_transit( $ill_request, [ { skip_api_request => 1 } ] );

Given a I<Koha::ILL::Request> object, notifies the item has been sent back

=cut

sub item_in_transit {
    my ( $self, $request, $options ) = @_;

    INNReach::Ill::InconsistentStatus->throw( "Status is not correct: " . $request->status )
        unless $request->status =~ m/^B/;    # needs to be borrowing site flow

    my $attrs = $request->extended_attributes;

    my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
    my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

    Koha::Database->schema->storage->txn_do(
        sub {

            # skip actual INN-Reach interactions in dev_mode
            if ( !$self->{configuration}->{$centralCode}->{dev_mode} && !$options->{skip_api_request} ) {

                my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                    {
                        endpoint    => "/innreach/v2/circ/intransit/$trackingId/$centralCode",
                        centralCode => $centralCode,
                    }
                );

                unless ( $response->is_success ) {

                    # Auto-recover: central has already moved past this state
                    # If ITEM IN TRANSIT is not in the allowed list, central already processed it.
                    my $allowed = $response->headers->header('X-IR-Allowed-Circulation') // '';
                    if ( $allowed && $allowed !~ /ITEM IN TRANSIT/i ) {
                        warn sprintf(
                            "[innreach] [ill_req=%s]\titem_in_transit rejected by central (stale state), marking as in transit locally. Allowed: %s",
                            $request->id, $allowed
                        );
                    } else {
                        INNReach::Ill::RequestFailed->throw(
                            method   => 'item_in_transit',
                            response => $response
                        );
                    }
                }
            }

            # Return the item first
            my $barcode = $attrs->find( { type => 'itemBarcode' } )->value;

            my $item = Koha::Items->find( { barcode => $barcode } );

            if ($item) {    # is the item still on the database
                my $checkout = Koha::Checkouts->find( { itemnumber => $item->id } );

                if ($checkout) {
                    $self->{plugin}->add_return( { barcode => $barcode } );
                }
            }

            my $biblio = Koha::Biblios->find( $request->biblio_id );

            if ($biblio) {    # is the biblio still on the database
                              # Remove the virtual items. there should only be one
                foreach my $item ( $biblio->items->as_list ) {
                    $item->delete( { skip_record_index => 1 } );
                }
                DelBiblio( $biblio->id );
            }

            $request->status('B_ITEM_IN_TRANSIT')->store;
        }
    );

    return $self;
}

=head3 return_uncirculated

    $command->return_uncirculated( $ill_request, [ { skip_api_request => 1 } ] );

Given a I<Koha::ILL::Request> object, notifies the owning site that the item is
being sent back without having circulated, and removes the virtual record.

=cut

sub return_uncirculated {
    my ( $self, $request, $options ) = @_;

    INNReach::Ill::InconsistentStatus->throw( "Status is not correct: " . $request->status )
        unless $request->status eq 'B_ITEM_RECEIVED';

    # The virtual item is deleted below, which fails while it is checked out: refuse
    # before telling central, or central and Koha would disagree
    my $biblio_for_check = $request->biblio_id ? Koha::Biblios->find( $request->biblio_id ) : undef;
    if ($biblio_for_check) {
        my $checkout =
            Koha::Checkouts->search( { itemnumber => [ map { $_->id } $biblio_for_check->items->as_list ] } )->next;
        INNReach::Ill::InconsistentStatus->throw(
            "The item is checked out (patron " . $checkout->borrowernumber . "): check it in first" )
            if $checkout;
    }

    my $attrs = $request->extended_attributes;

    my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
    my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

    Koha::Database->schema->storage->txn_do(
        sub {

            # skip actual INN-Reach interactions in dev_mode
            if ( !$self->{configuration}->{$centralCode}->{dev_mode} && !$options->{skip_api_request} ) {

                my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                    {
                        endpoint    => "/innreach/v2/circ/returnuncirculated/$trackingId/$centralCode",
                        centralCode => $centralCode,
                    }
                );

                unless ( $response->is_success ) {

                    # Auto-recover: central has already moved past this state
                    # If RETURN UNCIRCULATED is not in the allowed list, central already processed it.
                    my $allowed = $response->headers->header('X-IR-Allowed-Circulation') // '';
                    if ( $allowed && $allowed !~ /RETURN UNCIRCULATED/i ) {
                        warn sprintf(
                            "[innreach] [ill_req=%s]\treturn_uncirculated rejected by central (stale state), marking as returned uncirculated locally. Allowed: %s",
                            $request->id, $allowed
                        );
                    } else {
                        INNReach::Ill::RequestFailed->throw(
                            method   => 'return_uncirculated',
                            response => $response
                        );
                    }
                }
            }

            # Set the status first: cancelling the holds below calls the
            # after_hold_action hook, which must not act on this request again
            $request->status('B_ITEM_RETURN_UNCIRCULATED')->store;

            my $biblio = Koha::Biblios->find( $request->biblio_id );

            if ($biblio) {    # is the biblio still on the database
                foreach my $hold ( $biblio->holds->as_list ) {
                    $hold->cancel;
                }

                # Remove the virtual items. there should only be one
                foreach my $item ( $biblio->items->as_list ) {
                    $item->delete( { skip_record_index => 1 } );
                }
                DelBiblio( $biblio->id );
            } else {
                $self->{plugin}->innreach_warn( 'Linked biblio_id ('
                        . ( $request->biblio_id // 'null' )
                        . ') not on the DB for ILL request ('
                        . $request->id
                        . ')' );
            }
        }
    );

    return $self;
}

=head3 receive_unshipped

    $command->receive_unshipped( $ill_request, [ { skip_api_request => 1 } ] );

Given a I<Koha::ILL::Request> object, notifies the item has been received but no
I<itemshipped> message was received.

=cut

sub receive_unshipped {
    my ( $self, $request, $options ) = @_;

    INNReach::Ill::InconsistentStatus->throw( "Status is not correct: " . $request->status )
        unless $request->status =~ m/^B/;    # needs to be borrowing site flow

    my $attributes = $request->extended_attributes;

    my $trackingId  = $attributes->find( { type => 'trackingId' } )->value;
    my $centralCode = $attributes->find( { type => 'centralCode' } )->value;

    # skip actual INN-Reach interactions in dev_mode
    if ( !$self->{configuration}->{$centralCode}->{dev_mode} && !$options->{skip_api_request} ) {

        my $response = $self->{plugin}->get_ua($centralCode)->post_request(
            {
                endpoint    => "/innreach/v2/circ/receiveunshipped/$trackingId/$centralCode",
                centralCode => $centralCode,
            }
        );

        INNReach::Ill::RequestFailed->throw(
            method   => 'receive_unshipped',
            response => $response
        ) unless $response->is_success;
    }

    return $self;
}

=head3 final_checkin

    $command->final_checkin( $ill_request );

Given a I<Koha::ILL::Request> object, marks the request as checked in at the owning library.

=cut

sub final_checkin {
    my ( $self, $request ) = @_;

    INNReach::Ill::InconsistentStatus->throw( "Status is not correct: " . $request->status )
        unless $request->status =~ m/^B/;    # needs to be borrowing site flow

    $request->status('B_ITEM_CHECKED_IN')->store;

    return $self;
}

1;
