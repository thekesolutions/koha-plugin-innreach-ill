package Koha::Illbackends::INNReach::Base;

# Copyright Theke Solutions 2019
#
# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation; either version 3 of the License, or (at your option) any later
# version.
#
# Koha is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with Koha; if not, write to the Free Software Foundation, Inc.,
# 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

use Modern::Perl;

use DateTime;
use Try::Tiny qw(catch try);

use Koha::Database;

use C4::Circulation qw(AddReturn);
use C4::Context;
use C4::Reserves qw(AddReserve);

use Koha::Biblios;
use Koha::Checkouts;
use Koha::DateUtils qw(dt_from_string);
use Koha::Holds;
use Koha::Items;
use Koha::Patrons;

use Koha::Plugin::Com::Theke::INNReach;
use Koha::Plugin::Com::Theke::INNReach::Utils qw(add_virtual_record_and_item);

use INNReach::Commands::BorrowingSite;

=head1 NAME

Koha::Illbackends::INNReach::Base - Koha ILL Backend: INNReach

=head1 SYNOPSIS

Koha ILL implementation for the "INNReach" backend.

=head1 DESCRIPTION

=head2 Overview

The INN-Reach system acts as a broker for the ILL interactions between different
ILS.

=head2 On the INNReach backend

The INNReach backend is a simple backend that implements two flows:
- Owning site flow
- Borrowing site flow

=head1 API

=head2 Class methods

=cut

=head3 new

  my $backend = Koha::Illbackends::INNReach::Base->new;

=cut

sub new {

    # -> instantiate the backend
    my ($class) = @_;

    my $plugin = Koha::Plugin::Com::Theke::INNReach->new;

    my $self = {
        configuration => $plugin->configuration,
        plugin        => $plugin,
    };

    bless( $self, $class );
    return $self;
}

=head3 name

Return the name of this backend.

=cut

sub name {
    return "INNReach";
}

=head3 metadata

Return a hashref containing canonical values from the key/value
illrequestattributes store. We may want to ignore certain values
that we do not consider to be metadata

=cut

sub metadata {
    my ( $self, $request ) = @_;
    my $attrs       = $request->extended_attributes;
    my $metadata    = {};
    my @ignore      = ('requested_partners');
	my $core_fields = _get_core_fields();
    while ( my $attr = $attrs->next ) {
        my $type = $attr->type;
        if ( !grep { $_ eq $type } @ignore ) {
            my $name;
            $name = $core_fields->{$type} || ucfirst($type);
            $metadata->{$name} = $attr->value;
        }
    }
    return $metadata;
}

=head3 status_graph

This backend provides no additional actions on top of the core_status_graph.

=cut

sub status_graph {
    return {

        # status graph for owning site
        O_ITEM_REQUESTED => {
            prev_actions => [ ],
            id             => 'O_ITEM_REQUESTED',
            name           => 'Item Requested',
            ui_method_name => 'Item Requested',
            method         => q{},
            next_actions   => [ 'O_ITEM_SHIPPED', 'O_ITEM_CANCELLED_BY_US' ],
            ui_method_icon => q{},
        },
        O_LOCAL_HOLD  => {
            prev_actions => [ ],
            id             => 'O_LOCAL_HOLD',
            name           => 'Local hold requested',
            ui_method_name => 'Local hold requested',
            method         => q{},
            next_actions   => [ 'COMP' ],
            ui_method_icon => q{},
        },
        O_ITEM_CANCELLED => {
            prev_actions => [ 'O_ITEM_REQUESTED' ],
            id             => 'O_ITEM_CANCELLED',
            name           => 'Item request cancelled by requesting library',
            ui_method_name => 'Item request cancelled by requesting library',
            method         => q{},
            next_actions   => [ 'COMP' ],
            ui_method_icon => q{},
        },
        O_ITEM_CANCELLED_BY_US => {
            prev_actions => [ 'O_ITEM_REQUESTED' ],
            id             => 'O_ITEM_CANCELLED_BY_US',
            name           => 'Item request cancelled',
            ui_method_name => 'Cancel request',
            method         => 'cancel_request',
            next_actions   => [ 'COMP' ],
            ui_method_icon => 'fa-times',
        },
        O_ITEM_SHIPPED => {
            prev_actions => [ 'O_ITEM_REQUESTED' ],
            id             => 'O_ITEM_SHIPPED',
            name           => 'Item shipped to borrowing library',
            ui_method_name => 'Ship item',
            method         => 'item_shipped',
            next_actions   => [ 'O_PRINT_HOLD_SLIP', 'O_MARK_RETURNED' ],
            ui_method_icon => 'fa-send-o',
        },
        O_ITEM_RECEIVED_DESTINATION => {
            prev_actions => [ 'O_ITEM_SHIPPED' ],
            id             => 'O_ITEM_RECEIVED_DESTINATION',
            name           => 'Item received by borrowing library',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'O_ITEM_RECALLED', 'O_ITEM_CHECKED_IN', 'O_PRINT_HOLD_SLIP' ],
            ui_method_icon => q{},
        },
        O_ITEM_RECALLED => {
            prev_actions => [ 'O_ITEM_RECEIVED_DESTINATION' ],
            id             => 'O_ITEM_RECALLED',
            name           => 'Item recalled to borrowing library',
            ui_method_name => 'Recall item',
            method         => 'item_recalled',
            next_actions   => [ 'O_PRINT_HOLD_SLIP' ],
            ui_method_icon => 'fa-exclamation-circle',
        },
        O_ITEM_CLAIMED_RETURNED => {
            prev_actions => [ 'O_ITEM_RECEIVED_DESTINATION' ],
            id             => 'O_ITEM_CLAIMED_RETURNED',
            name           => 'Item claimed returned at borrowing library',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'O_PRINT_HOLD_SLIP' ],
            ui_method_icon => q{},
        },
        O_ITEM_IN_TRANSIT => {
            prev_actions => [ 'O_ITEM_RECEIVED_DESTINATION', 'O_ITEM_CLAIMED_RETURNED' ],
            id             => 'O_ITEM_IN_TRANSIT',
            name           => 'Item in transit from borrowing library',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'O_ITEM_CHECKED_IN', 'O_PRINT_HOLD_SLIP' ],
            ui_method_icon => 'fa-inbox',
        },
        O_ITEM_RETURN_UNCIRCULATED => {
            prev_actions => [ 'O_ITEM_RECEIVED_DESTINATION', 'O_ITEM_CLAIMED_RETURNED' ],
            id             => 'O_ITEM_RETURN_UNCIRCULATED',
            name           => 'Item in transit from borrowing library (uncirculated)',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'O_ITEM_CHECKED_IN' ],
            ui_method_icon => 'fa-inbox',
        },
        O_ITEM_CHECKED_IN => {
            prev_actions => [ 'O_ITEM_IN_TRANSIT' ],
            id             => 'O_ITEM_CHECKED_IN',
            name           => 'Item checked-in at owning library',
            ui_method_name => 'Check-in',
            method         => 'item_checkin',
            next_actions   => [ 'COMP' ],
            ui_method_icon => 'fa-inbox',
        },

        # status graph for borrowing site
        B_ITEM_REQUESTED => {
            prev_actions => [ ],
            id             => 'B_ITEM_REQUESTED',
            name           => 'Item requested to owning library',
            ui_method_name => 'Item requested to owning library',
            method         => q{},
            next_actions   => [ 'B_ITEM_CANCELLED_BY_US', 'B_RECEIVE_UNSHIPPED' ],
            ui_method_icon => q{},
        },
        B_ITEM_CANCELLED => {
            prev_actions => [ ],
            id             => 'B_ITEM_CANCELLED',
            name           => 'Item request cancelled by owning library',
            ui_method_name => 'Item request cancelled by owning library',
            method         => q{},
            next_actions   => [ 'COMP' ],
            ui_method_icon => q{},
        },
        B_ITEM_CANCELLED_BY_US => {
            prev_actions => [ 'B_ITEM_REQUESTED' ],
            id             => 'B_ITEM_CANCELLED_BY_US',
            name           => 'Item request cancelled',
            ui_method_name => 'Cancel request',
            method         => 'cancel_request_by_us',
            next_actions   => [ 'COMP' ],
            ui_method_icon => 'fa-times',
        },
        B_ITEM_SHIPPED => {
            prev_actions => [ ],
            id             => 'B_ITEM_SHIPPED',
            name           => 'Item shipped by owning library',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'B_ITEM_RECEIVED' ],
            ui_method_icon => q{},
        },
        B_RECEIVE_UNSHIPPED => { # will never be set. Only used to present a form
            prev_actions   => [ 'B_ITEM_REQUESTED' ],
            id             => 'B_RECEIVE_UNSHIPPED',
            name           => 'Item received (unshipped)',
            ui_method_name => 'Receive item (unshipped)',
            method         => 'receive_unshipped',
            next_actions   => [],
            ui_method_icon => 'fa-inbox',
        },
        B_ITEM_RECEIVED => {
            prev_actions => [ 'B_ITEM_SHIPPED' ],
            id             => 'B_ITEM_RECEIVED',
            name           => 'Item received',
            ui_method_name => 'Receive item',
            method         => 'item_received',
            next_actions   => [ 'B_ITEM_IN_TRANSIT', 'B_ITEM_CLAIMED_RETURNED', 'B_ITEM_RETURN_UNCIRCULATED' ],
            ui_method_icon => 'fa-inbox',
        },
        B_ITEM_RECALLED => {
            prev_actions => [ ],
            id             => 'B_ITEM_RECALLED',
            name           => 'Item recalled by owning library',
            ui_method_name => q{},
            method         => q{},
            next_actions   => [ 'B_ITEM_IN_TRANSIT' ],
            ui_method_icon => q{},
        },
        B_ITEM_CLAIMED_RETURNED => {
            prev_actions => [ 'B_ITEM_RECEIVED' ],
            id             => 'B_ITEM_CLAIMED_RETURNED',
            name           => 'Claimed as returned',
            ui_method_name => 'Claim returned',
            method         => 'claims_returned',
            next_actions   => [ 'B_ITEM_IN_TRANSIT' ],
            ui_method_icon => 'fa-exclamation-triangle',
        },
        B_ITEM_IN_TRANSIT => {
            prev_actions => [ 'B_ITEM_RECEIVED', 'B_ITEM_CLAIMED_RETURNED' ],
            id             => 'B_ITEM_IN_TRANSIT',
            name           => 'Item in transit to owning library',
            ui_method_name => 'Item in transit',
            method         => 'item_in_transit',
            next_actions   => [ ],
            ui_method_icon => 'fa-send-o',
        },
        B_ITEM_RETURN_UNCIRCULATED => {
            prev_actions => [ 'B_ITEM_RECEIVED' ],
            id             => 'B_ITEM_RETURN_UNCIRCULATED',
            name           => 'Item in transit to owning library (uncirculated)',
            ui_method_name => 'Return uncirculated',
            method         => 'return_uncirculated',
            next_actions   => [ ],
            ui_method_icon => 'fa-send-o',
        },
        B_ITEM_CHECKED_IN => {
            prev_actions => [ 'B_ITEM_IN_TRANSIT', 'B_ITEM_RETURN_UNCIRCULATED' ],
            id             => 'B_ITEM_CHECKED_IN',
            name           => 'Item checked-in at owning library',
            ui_method_name => 'Check-in',
            method         => q{},
            next_actions   => [ 'COMP' ],
            ui_method_icon => q{},
        },

        # Never set: offers 'Print hold slip' on lent items, to reprint the
        # HOLD_SLIP once the hold has been filled (Koha can't)
        O_MARK_RETURNED => {    # never set: closes a shipped request whose item came back
            prev_actions   => ['O_ITEM_SHIPPED'],
            id             => 'O_MARK_RETURNED',
            name           => 'Mark returned',
            ui_method_name => 'Mark returned',
            method         => 'mark_returned',
            next_actions   => [],
            ui_method_icon => 'fa-undo',
        },
        O_PRINT_HOLD_SLIP => {
            prev_actions => [
                'O_ITEM_SHIPPED',  'O_ITEM_RECEIVED_DESTINATION', 'O_ITEM_RECALLED', 'O_ITEM_CLAIMED_RETURNED',
                'O_ITEM_IN_TRANSIT'
            ],
            id             => 'O_PRINT_HOLD_SLIP',
            name           => 'Print hold slip',
            ui_method_name => 'Print hold slip',
            method         => 'print_hold_slip',
            next_actions   => [],
            ui_method_icon => 'fa-print',
        },

        # Never set, and not offered as actions: they let the 'force' buttons on
        # failed background jobs reach the methods below (Koha only calls backend
        # methods listed in the status graph)
        B_FORCE_ITEM_RECEIVED => {
            prev_actions   => [],
            id             => 'B_FORCE_ITEM_RECEIVED',
            name           => 'Item received (forced)',
            ui_method_name => q{},
            method         => 'force_item_received',
            next_actions   => [],
            ui_method_icon => q{},
        },
        B_FORCE_ITEM_IN_TRANSIT => {
            prev_actions   => [],
            id             => 'B_FORCE_ITEM_IN_TRANSIT',
            name           => 'Item in transit (forced)',
            ui_method_name => q{},
            method         => 'force_item_in_transit',
            next_actions   => [],
            ui_method_icon => q{},
        },
    };
}

=head2 Owning site methods

=head3 item_shipped

Method triggered by the UI, to notify the requesting site the item has been
shipped.

=cut

sub item_shipped {
    my ( $self, $params ) = @_;

    my $req   = $params->{request};
    my $attrs = $req->extended_attributes;

    my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
    my $centralCode = $attrs->find( { type => 'centralCode' } )->value;
    my $itemId      = $attrs->find( { type => 'itemId' } )->value;

    my $item = Koha::Items->find( $itemId );

    return try {
        Koha::Database->schema->storage->txn_do(
            sub {
                my $patron   = Koha::Patrons->find( $req->borrowernumber );
                my $checkout = Koha::Checkouts->find( { itemnumber => $itemId } );

                if ( $checkout ) {
                    if ( $checkout->borrowernumber != $req->borrowernumber ) {
                        return {
                            error   => 1,
                            status  => 'error_on_checkout',
                            message => "Item checked out to another patron.",
                            method  => 'item_shipped',
                            stage   => 'commit',
                            value   => q{},
                        };
                    }
                    # else {} # The item is already checked out to the right patron
                }
                else { # no checkout, proceed
                    $checkout = $self->{plugin}->add_issue( { patron => $patron, barcode => $item->barcode } );
                }

                # record checkout_id
                $self->{plugin}->new_ill_request_attr(
                    {
                        illrequest_id => $req->illrequest_id,
                        type          => 'checkout_id',
                        value         => $checkout->id,
                        readonly      => 0
                    }
                )->store;

                # update status
                $req->status('O_ITEM_SHIPPED')->store;
            }
        );

        my $response = $self->{plugin}->get_ua($centralCode)->post_request(
            {   endpoint    => "/innreach/v2/circ/itemshipped/$trackingId/$centralCode",
                centralCode => $centralCode,
                data        => {
                    callNumber  => $item->itemcallnumber // q{},
                    itemBarcode => $item->barcode // q{},
                }
            }
        );

        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'item_shipped',
            stage   => 'commit',
            next    => 'illview',
            value   => q{},
        };
    }
    catch {
        return {
            error   => 1,
            status  => 'error_on_checkout',
            message => "$_",
            method  => 'item_shipped',
            stage   => 'commit',
            value   => q{},
        };
    };
}

=head3 item_recalled

Method triggered by the UI, to notify the requesting site the item has been
recalled.

=cut

sub item_recalled {
    my ( $self, $params ) = @_;

    my $stage = $params->{other}->{stage};

    if ( !$stage || $stage eq 'init' ) { # initial form, allow choosing date
        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'item_recalled',
            stage   => 'form'
        };
    }
    else {
        my $req   = $params->{request};
        my $attrs = $req->extended_attributes;

        my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
        my $centralCode = $attrs->find( { type => 'centralCode' } )->value;
        my $itemId      = $attrs->find( { type => 'itemId' } )->value;

        my $recall_due_date = dt_from_string( $params->{other}->{recall_due_date} );

        return try {

            my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                {   endpoint    => "/innreach/v2/circ/recall/$trackingId/$centralCode",
                    centralCode => $centralCode,
                    data        => {
                        dueDateTime => $recall_due_date->epoch,
                    }
                }
            );

            $req->status('O_ITEM_RECALLED')->store;

            return {
                error   => 0,
                status  => q{},
                message => q{},
                method  => 'item_recalled',
                stage   => 'commit',
                next    => 'illview',
                value   => q{},
            };
        }
        catch {
            return {
                error   => 1,
                status  => 'error_on_recall',
                message => "$_",
                method  => 'item_recalled',
                stage   => 'commit',
                value   => q{},
            };
        };
    }
}

=head3 item_checkin

Method triggered by the UI, to notify the requesting site that the final
item check-in has taken place.

=cut

sub item_checkin {
    my ( $self, $params ) = @_;

    my $req   = $params->{request};
    my $attrs = $req->extended_attributes;

    my $trackingId  = $attrs->find({ type => 'trackingId' })->value;
    my $centralCode = $attrs->find({ type => 'centralCode' })->value;

    my $response = $self->{plugin}->get_ua($centralCode)->post_request(
        {   endpoint    => "/innreach/v2/circ/finalcheckin/$trackingId/$centralCode",
            centralCode => $centralCode,
        }
    );

    $req->status('O_ITEM_CHECKED_IN')->store;

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'item_checkin',
        stage   => 'commit',
        next    => 'illview',
        value   => q{},
    };
}

=head3 cancel_request

Method triggered by the UI, to cancel the request. Can only happen when the request
is on O_ITEM_REQUESTED status.

=cut

sub cancel_request {
    my ( $self, $params ) = @_;

    my $req = $params->{request};

    my $result = {
        status  => q{},
        message => q{},
        method  => 'illview',
        stage   => 'commit',
    };

    try {
        Koha::Database->schema->storage->txn_do(
            sub {
                my $attrs = $req->extended_attributes;

                my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
                my $centralCode = $attrs->find( { type => 'centralCode' } )->value;
                my $patronName  = $attrs->find( { type => 'patronName' } )->value;
                my $itemId      = $attrs->find( { type => 'itemId' } )->value;

                $req->status('O_ITEM_CANCELLED_BY_US')->store;

                # Cancel after the request status change, so the condition for the hook is not met
                my $hold = Koha::Holds->find( $attrs->find( { type => 'hold_id' } )->value );
                $hold->cancel
                    if $hold;

                # Make sure we notify the item status
                $self->{plugin}->schedule_task(
                    {
                        action         => 'modify',
                        central_server => $centralCode,
                        object_type    => 'item',
                        object_id      => $itemId,
                    }
                );

                # skip actual INN-Reach interactions in dev_mode
                unless ( $self->{configuration}->{$centralCode}->{dev_mode} ) {
                    my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                        {
                            endpoint    => "/innreach/v2/circ/owningsitecancel/$trackingId/$centralCode",
                            centralCode => $centralCode,
                            data        => {
                                localBibId => $req->biblio_id,
                                reason     => q{},
                                reasonCode => '7',
                                patronName => $patronName
                            }
                        }
                    );

                    INNReach::Ill::RequestFailed->throw( method => 'cancel_request', response => $response )
                        unless $response->is_success;
                }
            }
        );
    } catch {
        warn "[innreach] [cancel_request()] $_";

        $result->{status}   = 'innreach_error';
        $result->{error}    = 1;
        $result->{message}  = "$_ | " . $_->method . " - " . $_->response->decoded_content;
        $result->{stage}    = 'init';
        $result->{method}   = 'cancel_request';
        $result->{template} = 'cancel_request';
    };

    return $result;
}

=head2 Requesting site methods

=head3 item_received

Method triggered by the UI, to notify the owning site that the item has been
received.

=cut

sub item_received {
    my ( $self, $params ) = @_;

    my $req   = $params->{request};
    my $attrs = $req->extended_attributes;

    my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
    my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

    # skip actual INN-Reach interactions in dev_mode
    unless ( $self->{configuration}->{$centralCode}->{dev_mode} ) {
        my $response = $self->{plugin}->get_ua($centralCode)->post_request(
            {   endpoint    => "/innreach/v2/circ/itemreceived/$trackingId/$centralCode",
                centralCode => $centralCode,
            }
        );

        unless ( $response->is_success ) {

            # Auto-recover: central already moved past this state
            my $allowed = $response->headers->header('X-IR-Allowed-Circulation') // '';
            if ( $allowed && $allowed !~ /ITEM RECEIVED/i ) {
                warn sprintf(
                    "[innreach] [ill_req=%s]\titem_received rejected by central (stale state), marking received locally. Allowed: %s",
                    $req->id, $allowed
                );
            } else {
                INNReach::Ill::RequestFailed->throw( method => 'item_received', response => $response );
            }
        }
    }

    $req->status('B_ITEM_RECEIVED')->store;

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'item_received',
        stage   => 'commit',
        next    => 'illview',
        value   => q{},
    };
}

=head3 receive_unshipped

Method triggered by the UI, to notify the owning site that the item has been
received.

=cut

sub receive_unshipped {
    my ( $self, $params ) = @_;

    my $stage = $params->{other}->{stage};

    if ( !$stage || $stage eq 'init' ) {    # initial form, allow choosing date
        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'receive_unshipped',
            stage   => 'form'
        };
    } else {                                # confirm

        my $req   = $params->{request};
        my $attrs = $req->extended_attributes;

        my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
        my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

        my $attributes = {
            callNumber  => $params->{other}->{item_callnumber},
            itemBarcode => $params->{other}->{item_barcode},
        };

        my $barcode = $params->{other}->{item_barcode};
        my $config  = $self->{configuration}->{$centralCode};

        my $schema = Koha::Database->new->schema;
        try {
            $schema->txn_do(
                sub {
                    # check if already catalogued. INN-Reach requires no barcode collision
                    my $item = Koha::Items->find( { barcode => $barcode } );

                    if ($item) {

                        # already exists, add suffix
                        my $i = 1;
                        my $done;

                        while ( !$done ) {
                            my $tmp_barcode = $barcode . "-$i";
                            $item = Koha::Items->find( { barcode => $tmp_barcode } );

                            if ( !$item ) {
                                $barcode = $tmp_barcode;
                                $done    = 1;
                            } else {
                                $i++;
                            }
                        }

                        $attributes->{barcode_collision} = 1;
                    }

                    # Create the MARC record and item
                    $item = add_virtual_record_and_item(
                        {
                            req         => $req,
                            config      => $config,
                            call_number => $attributes->{callNumber},
                            barcode     => $barcode,
                        }
                    );

                    # Place a hold on the item
                    my $patron_id = $req->borrowernumber;

                    my $hold_id = AddReserve(
                        {
                            branchcode       => $req->branchcode,
                            borrowernumber   => $patron_id,
                            biblionumber     => $item->biblionumber,
                            priority         => 1,
                            reservation_date => undef,
                            expiration_date  => undef,
                            notes            => $config->{default_hold_note} // 'Placed by ILL',
                            title            => q{},
                            itemnumber       => $item->id,
                            found            => undef,
                            itemtype         => $item->effective_itemtype
                        }
                    );

                    $attributes->{hold_id} = $hold_id;

                    # Update request
                    $req->biblio_id( $item->biblionumber )->status('B_ITEM_RECEIVED')->store;

                    $self->{plugin}->add_or_update_attributes(
                        {
                            attributes => $attributes,
                            request    => $req,
                        }
                    );

                    my $commands = INNReach::Commands::BorrowingSite->new( { plugin => $self->{plugin} } );
                    try {
                        $commands->receive_unshipped($req);
                    } catch {
                        if ( ref($_) eq 'INNReach::Ill::RequestFailed' ) {
                            my $response = $_->response;
                            if ( $response->headers->header('X-IR-Allowed-Circulation') eq '[ITEM RECEIVED]' ) {
                                # we missed an 'itemshipped' message, and INN-Reach is rejecting
                                # the 'receiveunshipped' message we try to send. We are good, send itemreceived.
                                return $commands->item_received($req);
                            }
                        } else {
                            # unhandled exception!
                            $_->rethrow();
                        }
                    };
                }
            );
        } catch {
            $self->{plugin}->innreach_warn("$_");
            return {
                error   => 1,
                status  => q{},
                message => "$_",
                method  => 'receive_unshipped',
                stage   => 'form'
            };
        };
    }

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'receive_unshipped',
        stage   => 'commit',
        next    => 'illview',
        value   => q{},
    };
}


=head3 item_in_transit

Method triggered by the UI, to notify the owning site the item has been
sent back to them and is in transit.

=cut

sub item_in_transit {
    my ( $self, $params ) = @_;

    return try {

        INNReach::Commands::BorrowingSite->new( { plugin => $self->{plugin} } )->item_in_transit( $params->{request} );

        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'item_in_transit',
            stage   => 'commit',
            next    => 'illview',
            value   => q{},
        };
    } catch {
        return {
            error   => 1,
            status  => 'item_in_transit_error',
            message => "$_",
            method  => 'item_in_transit',
            stage   => 'error',
            value   => q{},
        };
    };
}

=head3 return_uncirculated

Method triggered by the UI, to notify the owning site the item has been
sent back to them and is in transit.

=cut

sub return_uncirculated {
    my ( $self, $params ) = @_;

    return try {

        INNReach::Commands::BorrowingSite->new( { plugin => $self->{plugin} } )
            ->return_uncirculated( $params->{request} );

        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'return_uncirculated',
            stage   => 'commit',
            next    => 'illview',
            value   => q{},
        };
    } catch {
        return {
            error   => 1,
            status  => 'return_uncirculated_error',
            message => "$_",
            method  => 'return_uncirculated',
            stage   => 'error',
            value   => q{},
        };
    };
}

=head3 mark_returned

Triggered by the 'Mark returned' action on a lent request in I<O_ITEM_SHIPPED>,
whose item came back without the borrowing library receiving it. Checking such an
item in checks it out again to the ILL partner, so after a confirmation this closes
the request locally (I<O_ITEM_CHECKED_IN>) and checks the item in. The central
server is not notified.

=cut

sub mark_returned {
    my ( $self, $params ) = @_;

    my $stage = $params->{other}->{stage} // q{};

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'mark_returned',
        stage   => 'form',
        value   => q{},
    } unless $stage eq 'confirm';

    my $request = $params->{request};

    return try {
        INNReach::Ill::InconsistentStatus->throw(
            "Status is not correct: " . $request->status . " (expected O_ITEM_SHIPPED)" )
            unless $request->status eq 'O_ITEM_SHIPPED';

        my $item_id_attr = $request->extended_attributes->find( { type => 'itemId' } );
        my $item         = $item_id_attr ? Koha::Items->find( $item_id_attr->value ) : undef;

        Koha::Database->schema->storage->txn_do(
            sub {
                # Close the request first: the checkin hook then leaves the item checked in
                $self->{plugin}->owning_commands->final_checkin( $request, { skip_api_request => 1 } );

                AddReturn( $item->barcode, C4::Context->userenv->{branch} )
                    if $item && $item->checkout;
            }
        );

        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => 'mark_returned',
            stage   => 'commit',
            next    => 'illview',
            value   => q{},
        };
    } catch {
        return {
            error   => 1,
            status  => 'mark_returned_error',
            message => "$_",
            method  => 'mark_returned',
            stage   => 'error',
            value   => q{},
        };
    };
}

=head3 print_hold_slip

Triggered by the 'Print hold slip' action: shows the request's HOLD_SLIP, ready
to print. It works once the hold has been filled, which Koha can't print anymore.

=cut

sub print_hold_slip {
    my ( $self, $params ) = @_;

    my $req     = $params->{request};
    my $hold_id = $req->extended_attributes->find( { type => 'hold_id' } );

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'print_hold_slip',
        stage   => 'show',
        value   => {
            has_hold => $hold_id ? 1 : 0,
            slip_url => '/api/v1/contrib/innreach/koha/ill_requests/' . $req->id . '/print_slips/HOLD_SLIP',
        },
    };
}

=head3 force_item_received

Triggered by the 'Force mark as received' button on a failed I<item received>
background job: marks the request as received without notifying the central
server.

=cut

sub force_item_received {
    my ( $self, $params ) = @_;

    return $self->_force_command( $params, 'item_received', ['B_ITEM_SHIPPED'] );
}

=head3 force_item_in_transit

Triggered by the 'Force mark as in transit' button on a failed I<item in transit>
background job: marks the request as in transit without notifying the central
server.

=cut

sub force_item_in_transit {
    my ( $self, $params ) = @_;

    return $self->_force_command(
        $params, 'item_in_transit',
        [ 'B_ITEM_RECEIVED', 'B_ITEM_RECALLED', 'B_ITEM_CLAIMED_RETURNED' ]
    );
}

=head3 _force_command

    return $self->_force_command( $params, $command, $statuses );

Runs the borrowing site I<$command> on the request with I<skip_api_request>, if
the request is in one of I<$statuses> (the ones the action can follow).

=cut

sub _force_command {
    my ( $self, $params, $command, $statuses ) = @_;

    my $method = "force_$command";

    return try {
        my $status = $params->{request}->status;
        INNReach::Ill::InconsistentStatus->throw(
            "Status is not correct: $status (expected " . join( ', ', @{$statuses} ) . ')' )
            unless grep { $_ eq $status } @{$statuses};

        $self->{plugin}->borrowing_commands->$command( $params->{request}, { skip_api_request => 1 } );

        return {
            error   => 0,
            status  => q{},
            message => q{},
            method  => $method,
            stage   => 'commit',
            next    => 'illview',
            value   => q{},
        };
    } catch {
        return {
            error   => 1,
            status  => "${method}_error",
            message => "$_",
            method  => $method,
            stage   => 'error',
            value   => q{},
        };
    };
}

=head3 cancel_request_by_us

Method triggered by the UI, to cancel the request. Can only happen when the request
is on B_ITEM_REQUESTED status.

=cut

sub cancel_request_by_us {
    my ( $self, $params ) = @_;

    my $req = $params->{request};

    my $result = {
        status  => q{},
        message => q{},
        method  => 'illview',
        stage   => 'commit',
    };

    try {
        Koha::Database->schema->storage->txn_do(
            sub {
                my $attrs = $req->extended_attributes;

                my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
                my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

                $req->status('B_ITEM_CANCELLED_BY_US')->store;

                # skip actual INN-Reach interactions in dev_mode
                unless ( $self->{configuration}->{$centralCode}->{dev_mode} ) {
                    my $response = $self->{plugin}->get_ua($centralCode)->post_request(
                        {
                            endpoint    => "/innreach/v2/circ/cancelitemhold/$trackingId/$centralCode",
                            centralCode => $centralCode,
                        }
                    );

                    INNReach::Ill::RequestFailed->throw( method => 'cancel_request_by_us', response => $response )
                        unless $response->is_success;
                }
            }
        );
    } catch {
        $result->{status}   = 'innreach_error';
        $result->{error}    = 1;
        $result->{stage}    = 'init';
        $result->{method}   = 'cancel_request_by_us';
        $result->{template} = 'cancel_request_by_us';

        if ( ref($_) eq 'INNReach::Ill::RequestFailed' ) {
            $result->{message} = "$_ | " . $_->method . " - " . $_->response->decoded_content;
            warn "[innreach] [cancel_request_by_us()] " . $result->{message};
        } else {
            $result->{message} = "$_";
            warn "[innreach] [cancel_request_by_us()] $_"
        }
    };

    return $result;
}

=head3 claims_returned

Method triggered by the UI, to notify the owning site that the item has been
claimed returned.

=cut

sub claims_returned {
    my ( $self, $params ) = @_;

    my $req   = $params->{request};
    my $attrs = $req->extended_attributes;

    my $trackingId  = $attrs->find( { type => 'trackingId' } )->value;
    my $centralCode = $attrs->find( { type => 'centralCode' } )->value;

    my $response = $self->{plugin}->get_ua($centralCode)->post_request(
        {   endpoint    => "/innreach/v2/circ/claimsreturned/$trackingId/$centralCode",
            centralCode => $centralCode,
            data        => {
                claimsReturnedDate => dt_from_string()->epoch
            }
        }
    );

    $req->status('B_ITEM_CLAIMED_RETURNED')->store;

    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'claims_returned',
        stage   => 'commit',
        next    => 'illview',
        value   => q{},
    };
}

=head3 capabilities

    $capability = $backend->capabilities($name);

Return the sub implementing a capability selected by I<$name>, or 0 if that
capability is not implemented.

=cut

sub capabilities {
    my ( $self, $name ) = @_;
    my ($query) = @_;

    my $capabilities = {
        item_recalled => sub { $self->item_recalled(@_); }
    };

    return $capabilities->{$name};
}

=head2 Helper methods

=head3 create

=cut

sub create {
    return {
        error   => 0,
        status  => q{},
        message => q{},
        method  => 'create',
        stage   => q{},
        next    => 'illview',
        value   => q{},
    };
}

=head3 _get_core_fields

Return a hashref of core fields

=cut

sub _get_core_fields {
    return {
        type            => 'Type',
        title           => 'Title',
        container_title => 'Container Title',
        author          => 'Author',
        isbn            => 'ISBN',
        issn            => 'ISSN',
        part_edition    => 'Part / Edition',
        volume          => 'Volume',
        year            => 'Year',
        article_title   => 'Part Title',
        article_author  => 'Part Author',
        article_pages   => 'Part Pages',
    };
}

=head1 AUTHORS

Tomás Cohen Arazi <tomascohen@theke.io>

=cut

1;
