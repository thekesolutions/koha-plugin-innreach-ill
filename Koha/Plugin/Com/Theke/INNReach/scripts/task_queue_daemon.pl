#!/usr/bin/perl

# This file is part of Koha.
#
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

use Getopt::Long;
use JSON qw(decode_json encode_json);
use Pod::Usage;
use Try::Tiny qw(catch try);

use C4::Context;

use Koha::Biblios;
use Koha::Plugin::Com::Theke::INNReach;

use Koha::Script;

my $daemon_sleep    = 1;
my $verbose_logging = 0;
my $help            = 0;

my $result = GetOptions(
    'help|?'  => \$help,
    'v'       => \$verbose_logging,
    'sleep=s' => \$daemon_sleep,
);

if ( not $result or $help ) {
    pod2usage(1);
}

my $dbh;
our $plugin;
my $configuration_seen;

while (1) {
    try {

        refresh_plugin();
        run_queued_tasks();

    } catch {
        if ( $@ && $verbose_logging ) {
            warn "Warning : $@\n";
        }
    };

    sleep $daemon_sleep;
}

=head3 refresh_plugin

Loads the plugin again when its stored configuration has changed. The plugin
keeps the configuration it was created with (e.g. in its contribution objects),
so without this, tasks queued after a configuration change (such as contributing
the items of a newly mapped item type) would fail until the daemon is restarted.

=cut

sub refresh_plugin {
    my $configuration = Koha::Plugin::Com::Theke::INNReach->new->retrieve_data('configuration') // q{};

    return if $plugin && defined $configuration_seen && $configuration eq $configuration_seen;

    warn "Configuration changed, reloading it\n" if $plugin && $verbose_logging;
    $plugin             = Koha::Plugin::Com::Theke::INNReach->new;
    $configuration_seen = $configuration;

    return;
}

=head3 run_queued_tasks

=cut

sub run_queued_tasks {
    my ($args) = @_;

    my $dbh   = C4::Context->dbh;
    my $table = $plugin->get_qualified_table_name('task_queue');

    my $query = $dbh->prepare(
        qq{
        SELECT
            id,
            object_type,
            object_id,
            payload,
            action,
            attempts,
            timestamp,
            central_server,
	    status
        FROM
            $table
        WHERE
            ( status='queued' OR
            status='retry' )
            AND (
                 run_after IS NULL
              OR run_after < NOW()
            )
	ORDER BY timestamp ASC
	LIMIT 100
    }
    );

    $query->execute;
    while ( my $task = $query->fetchrow_hashref ) {
        do_task( { task => $task, } );
    }
}

=head3 do_task

=cut

sub do_task {
    my ($args) = @_;

    my $task   = $args->{task};

    unless ($task) {
        warn "'do_task' called without the 'task' param! Beware!";
        return 1;
    }

    my $object_type = $task->{object_type};
    my $object_id   = $task->{object_id};
    my $action      = $task->{action};

    if ( $object_type eq 'biblio' ) {
        if ( $action eq 'create' ) {
            do_biblio_contribute( { biblio_id => $object_id, task => $task } );
        } elsif ( $action eq 'modify' ) {
            do_biblio_contribute( { biblio_id => $object_id, task => $task } );
        } elsif ( $action eq 'delete' ) {
            do_biblio_decontribute( { biblio_id => $object_id, task => $task } );
        }
    } elsif ( $object_type eq 'item' ) {
        if ( $action eq 'create' || $action eq 'modify' ) {
            handle_item_action( { item_id => $object_id, task => $task } );
        } elsif ( $action eq 'delete' ) {
            do_item_decontribute( { item_id => $object_id, task => $task } );
        } elsif ( $action eq 'renewal' ) {
            handle_item_renewal( { item_id => $object_id, task => $task } );
        }
    } else {
        mark_task( { task => $task, status => 'skipped', error => "Unhandled object_type ($object_type)" } );
    }
}

=head3 do_biblio_contribute

=cut

sub do_biblio_contribute {
    my ($args) = @_;

    my $biblio_id = $args->{biblio_id};
    my $task      = $args->{task};

    my $central_server = $task->{central_server};

    try {
        my $contribution = $plugin->contribution($central_server);
        my $result       = $contribution->contribute_bib( { biblio_id => $biblio_id } );
        if ($result) {
            if ( can_retry( $task ) ) {
                retry_task( { task => $task, error => $result } );
            } else {
                error_task( { task => $task, error => $result } );
            }
        } else {
            $result = $contribution->contribute_all_bib_items_in_batch( { biblio => Koha::Biblios->find($biblio_id) } );
            if ($result) {
                if ( can_retry($task) ) {
                    retry_task( { task => $task, error => $result } );
                } else {
                    error_task( { task => $task, error => $result } );
                }
            } else {
                mark_task( { task => $task, status => 'success' } );
            }
        }
    } catch {
        if ( ref($_) eq 'INNReach::Ill::UnknownBiblioId' ) {
            mark_task( { task => $task, status => 'skipped', error => 'Biblio not found' } );
            return 1;
        } else {
            error_task( { task => $task, error => "$_" } );
        }
    };

    return 1;
}

=head3 do_biblio_decontribute

=cut

sub do_biblio_decontribute {
    my ($args) = @_;

    my $biblio_id = $args->{biblio_id};
    my $task      = $args->{task};

    my $central_server = $task->{central_server};

    try {
        my $contribution = $plugin->contribution($central_server);
        my $result       = $contribution->decontribute_bib( { biblio_id => $biblio_id } );
        if ($result) {
            if ( $result =~ m/No bib record found with specified recid/ ) {
                mark_task( { task => $task, status => 'skipped', error => $result } );
            } else {
                if ( can_retry($task) ) {
                    retry_task( { task => $task, error => $result } );
                } else {
                    error_task( { task => $task, error => $result } );
                }
            }
        } else {
            mark_task( { task => $task, status => 'success' } );
        }
    } catch {
        error_task( { task => $task, error => "$_" } );
    };

    return 1;
}

=head3 handle_item_action

This sub handles item actions.

=cut

sub handle_item_action {
    my ($args) = @_;

    my $item_id = $args->{item_id};
    my $task    = $args->{task};

    my $central_server = $task->{central_server};

    if ( $task->{action} eq 'modify' || $task->{action} eq 'create' ) {

        my $contribution = $plugin->contribution($central_server);

        # should item be contributed?
        my $item = Koha::Items->find($item_id);

        unless ($item) {
            mark_task( { task => $task, status => 'skipped', error => 'Item not found' } );
            return 1;
        }

        if ( $contribution->should_item_be_contributed( { item => $item } ) ) {

            # It is contributable.
            return do_item_contribute($args);
        } else {

            # Decontribute if necessary
            if ( $task->{action} eq 'modify' ) {
                return do_item_decontribute($args);
            } else {

                # New, and not contributable.
                mark_task(
                    { task => $task, status => 'skipped', error => "Item not contributable based on configuration" } );

            }
        }
    }

    return 1;
}

=head3 do_item_contribute

=cut

sub do_item_contribute {
    my ($args) = @_;

    my $item_id = $args->{item_id};
    my $task    = $args->{task};

    my $central_server = $task->{central_server};
    my $contribution   = $plugin->contribution($central_server);

    my $item = Koha::Items->find($item_id);

    unless ($item) {
        mark_task( { task => $task, status => 'skipped', error => 'Item not found' } );
    }

    my $biblio_id = $item->biblionumber;

    try {
        my $result = $contribution->contribute_batch_items(
            {
                items     => Koha::Items->search( { itemnumber => $item->itemnumber } ),
                biblio_id => $biblio_id
            }
        );
        if ($result) {
            if ( can_retry($task) ) {
                retry_task( { task => $task, error => $result });
            } else {
                error_task( { task => $task, error => $result } );
            }
        } else {
            mark_task( { task => $task, status => 'success' } );
        }
    } catch {
        error_task( { task => $task, error => "$_" } );
    };

    return 1;
}

=head3 do_item_decontribute

=cut

sub do_item_decontribute {
    my ($args) = @_;

    my $item_id = $args->{item_id};
    my $task    = $args->{task};

    my $central_server = $task->{central_server};
    my $contribution   = $plugin->contribution($central_server);

    try {
        my $result = $contribution->decontribute_item( { item_id => $item_id } );
        if ($result) {
            if ( $result =~ m/No item record found with specified recid/ ) {
                mark_task( { task => $task, status => 'skipped', error => $result } );
            } else {
                if ( can_retry($task) ) {
                    retry_task( { task => $task, error => $result } );
                } else {
                    error_task( { task => $task, error => $result } );
                }
            }
        } else {
            mark_task( { task => $task, status => 'success' } );
        }
    } catch {
        error_task( { task => $task, error => "$_" } );
    };

    return 1;
}

sub handle_item_renewal {
    my ($args) = @_;

    my $item_id = $args->{item_id};
    my $task    = $args->{task};
    my $payload = decode_json( $task->{payload} );

    my $central_server = $task->{central_server};
    my $contribution   = $plugin->contribution($central_server);

    try {
        my $result = $contribution->notify_borrower_renew(
            {
                item_id  => $item_id,
                date_due => $payload->{date_due}
            }
        );
        if ($result) {
            if ( can_retry($task) ) {
                retry_task( { task => $task, error => $result } );
            } else {
                error_task( { task => $task, error => $result } );
            }
        } else {
            mark_task( { task => $task, status => 'success' } );
        }
    } catch {
        error_task( { task => $task, error => "$_" } );
    };
}

sub mark_task {
    my ($args)   = @_;
    my $task     = $args->{task};
    my $status   = $args->{status};
    my $task_id  = $task->{id};
    my $attempts = $task->{attempts} // 0;
    my $error    = $args->{error};

    my $dbh = C4::Context->dbh;

    my $table  = $plugin->get_qualified_table_name('task_queue');

    $attempts++ if $status eq 'retry';

    my $query;
    if ( defined $error ) {
        my $encoded_error;
        if ( ref($error) eq 'HASH' ) {
            $encoded_error = encode_json($error);
        } else {
            $encoded_error = $error;
        }
        print STDERR
            "[innreach][ERROR] Task ($task_id) failed | $task->{action} $task->{object_type} $task->{object_id} ($status): "
            . $encoded_error . "\n";
        $query = $dbh->prepare(
            qq{
            UPDATE
                $table
            SET
                status='$status',
                attempts=$attempts,
                last_error='$encoded_error'
            WHERE
                id=$task_id
        }
        );
    } else {
        print STDOUT
            "[innreach][INFO] Task ($task_id) success | $task->{action} $task->{object_type} $task->{object_id}\n";
        $query = $dbh->prepare(
            qq{
            UPDATE
                $table
            SET
                status='$status',
                attempts=$attempts
            WHERE
                id=$task_id
        }
        );
    }

    $query->execute;
}

sub can_retry {
    my ($task) = @_;

    my $max_retries = $plugin->configuration->{ $task->{central_server} }->{contribution}->{max_retries} // 10;

    if ( $task->{attempts} <= $max_retries ) {
        return 1;
    } else {
        return 0;
    }
}

sub retry_task {
    my ($args) = @_;

    my $task  = $args->{task};
    my $error = $args->{error};

    my $attempts = $task->{attempts} // 0;

    my $dbh   = C4::Context->dbh;
    my $table = $plugin->get_qualified_table_name('task_queue');

    my $default_retry_delay = $plugin->configuration->{$task->{central_server}}->{default_retry_delay} // 120;

    $attempts++;

    my $encoded_error = q{};
    my $task_id       = $task->{id};

    if ( defined $error ) {
        if ( ref($error) eq 'HASH' ) {
            $encoded_error = encode_json($error);
        } else {
            $encoded_error = $error;
        }
    }

    print STDERR
        "[innreach][ERROR] Task ($task_id) failed | $task->{action} $task->{object_type} $task->{object_id} (retry): "
        . $encoded_error . "\n";

    my $query = $dbh->prepare(
        qq{
        UPDATE
            $table
        SET
            status='retry',
            attempts=$attempts,
            last_error='$encoded_error',
            run_after=DATE_ADD(NOW(), INTERVAL $default_retry_delay SECOND)
        WHERE
            id=$task_id
    }
    );

    $query->execute;
}

sub error_task {
    my ($args) = @_;

    my $task  = $args->{task};
    my $error = $args->{error};

    my $dbh   = C4::Context->dbh;
    my $table = $plugin->get_qualified_table_name('task_queue');

    my $encoded_error = q{};
    my $task_id       = $task->{id};

    if ( defined $error ) {
        if ( ref($error) eq 'HASH' ) {
            $encoded_error = encode_json($error);
        } else {
            $encoded_error = $error;
        }
    }

    print STDERR
        "[innreach][ERROR] Task ($task_id) failed | $task->{action} $task->{object_type} $task->{object_id} (error): "
        . $encoded_error . "\n";

    my $query = $dbh->prepare(
        qq{
        UPDATE
            $table
        SET
            status='error',
            last_error='$encoded_error'
        WHERE
            id=$task_id
    }
    );

    $query->execute;
}

=head1 NAME

task_queue_daemon.pl

=head1 SYNOPSIS

task_queue_daemon.pl -s 5

 Options:
   -?|--help        brief help message
   -v               Be verbose
   --sleep N        Polling frecquency

=head1 OPTIONS

=over 8

=item B<--help|-?>

Print a brief help message and exits

=item B<-v>

Be verbose

=item B<--sleep N>

Use I<N> as the database polling frecquency.

=back

=head1 DESCRIPTION

A task queue processor daemon that takes care of updating INN-Reach central's server information
on catalog changes (both bibliographic records and holdings information) as well as relevant circulation
events.

=cut
