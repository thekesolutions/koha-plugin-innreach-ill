package INNReach::BackgroundJobs::ContributeItemTypes;

# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use base 'Koha::BackgroundJob';

use Try::Tiny qw(catch try);

use Koha::Items;

use Koha::Plugin::Com::Theke::INNReach::Exceptions;

=head1 NAME

INNReach::BackgroundJobs::ContributeItemTypes - Background task for queueing the
contribution of items whose item types have just been mapped.

It doesn't talk to the central server itself: it adds a contribution task for
each pending item to the plugin's task queue, where the task queue daemon picks
them up.

This is a subclass of Koha::BackgroundJob.

=head1 API

=head2 Class methods

=head3 job_type

Define the job type of this job

=cut

sub job_type {
    return 'plugin_innreach_contribute_itypes';
}

=head3 process

Queue a contribution task for every pending item of the passed item types.

=cut

sub process {
    my ( $self, $args ) = @_;

    $self->start;

    my @messages;
    my $queued = 0;

    my $central_server = $args->{central_server};
    my $itypes         = $args->{itypes};

    require Koha::Plugin::Com::Theke::INNReach;
    my $plugin = Koha::Plugin::Com::Theke::INNReach->new;

    try {
        my $contribution = $plugin->contribution($central_server);

        # Computed now rather than at enqueue time, so items contributed in between are skipped
        my @item_ids = $contribution->filter_items_by_pending_contribution(
            {
                items  => Koha::Items->new,
                itypes => $itypes,
            }
        )->get_column('itemnumber');

        $self->set( { size => scalar @item_ids } )->store;

        foreach my $item_id (@item_ids) {
            $plugin->schedule_task(
                {
                    action         => 'create',
                    central_server => $central_server,
                    object_type    => 'item',
                    object_id      => $item_id,
                }
            );
            $queued++;
            $self->step;
        }

        push @messages, {
            type           => 'success',
            code           => 'items_queued',
            count          => $queued,
            central_server => $central_server,
        };
    } catch {
        push @messages, {
            type  => 'error',
            code  => 'unhandled_error',
            error => "$_",
        };

        $self->set( { status => 'failed' } );
    };

    my $data = $self->decoded_data;
    $data->{messages} = \@messages;
    $data->{report}   = {
        central_server => $central_server,
        itypes         => $itypes,
        queued         => $queued,
    };

    return $self->finish($data);
}

=head3 enqueue

Enqueue the new job.

=cut

sub enqueue {
    my ( $self, $args ) = @_;

    INNReach::Ill::MissingParameter->throw( param => 'central_server' )
        unless $args->{central_server};

    INNReach::Ill::MissingParameter->throw( param => 'itypes' )
        unless $args->{itypes} && ref( $args->{itypes} ) eq 'ARRAY' && @{ $args->{itypes} };

    # The real size is only known once the job runs, see process()
    return $self->SUPER::enqueue(
        {
            job_args => {
                central_server => $args->{central_server},
                itypes         => $args->{itypes},
            },
            job_size => 1,
        }
    );
}

1;
