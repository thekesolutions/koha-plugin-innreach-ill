package Koha::Plugin::Com::Theke::INNReach;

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

use base qw(Koha::Plugins::Base);

use Encode;
use List::MoreUtils qw(any);
use Module::Metadata;
use Mojo::JSON qw(decode_json encode_json to_json);
use YAML::XS;

use C4::Context;
use C4::Circulation qw(AddIssue AddReturn);
use C4::Reserves    qw(AddReserve);

use Koha::AuthorisedValues;
use Koha::BiblioFrameworks;
use Koha::Biblios;
use Koha::ClassSources;
use Koha::Database;
use Koha::Items;
use Koha::ItemTypes;
use Koha::Libraries;
use Koha::MarcSubfieldStructures;
use Koha::Patron::Categories;
use Koha::Patrons;

use Koha::Plugin::Com::Theke::INNReach::Contribution;
use Koha::Plugin::Com::Theke::INNReach::OAuth2;

BEGIN {
    my $path = Module::Metadata->find_module_by_name(__PACKAGE__);
    $path =~ s!\.pm$!/lib!;
    unshift @INC, $path;
}

our $VERSION = "6.1.0";

our $metadata = {
    name            => 'INN-Reach connector plugin for Koha',
    author          => 'Theke Solutions',
    date_authored   => '2018-09-10',
    date_updated    => "1970-01-01",
    minimum_version => '24.0500000',
    maximum_version => undef,
    version         => $VERSION,
    description     => 'INN-Reach ILL integration module.',
    namespace       => 'innreach',
};

=head1 Koha::Plugin::Com::Theke::INNReach

INN-Reach connector plugin for Koha

=head2 Plugin methods

=head3 new

Constructor:

    my $plugin = Koha::Plugin::Com::Theke::INNReach->new;

=cut

sub new {
    my ( $class, $args ) = @_;

    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    my $self = $class->SUPER::new($args);

    # Load BackgroundJobs modules on-demand to avoid redefinition warnings
    # but ensure they're available when needed
    require INNReach::BackgroundJobs::BorrowingSite::ItemInTransit;
    require INNReach::BackgroundJobs::BorrowingSite::ItemReceived;
    require INNReach::BackgroundJobs::ContributeItemTypes;
    require INNReach::BackgroundJobs::BorrowingSite::ReturnUncirculated;
    require INNReach::BackgroundJobs::OwningSite::CancelRequest;
    require INNReach::BackgroundJobs::OwningSite::FinalCheckin;
    require INNReach::BackgroundJobs::OwningSite::ItemShipped;

    return $self;
}

=head3 configure

Plugin configuration method

=cut

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->{'cgi'};

    # 'yaml' renders the raw YAML editor, anything else the form editor
    my $view     = ( $cgi->param('view') // q{} ) eq 'yaml' ? 'yaml' : 'gui';
    my $template = $self->get_template( { file => $view eq 'yaml' ? 'configure.tt' : 'configure_gui.tt' } );

    my $op = $cgi->param('op') // q{};

    my $pending_contributions;
    my $contribute_job_id;
    my @contribute_errors;
    my $not_saved;
    my $agencies_synced;
    my $agencies_tab;

    if ( $op eq 'cud-save' ) {

        my $submitted = $cgi->param('configuration') // q{};

        # Refuse location codes over the limit. Unparseable YAML is still saved, and reported below
        my $new_configuration = eval { YAML::XS::Load( Encode::encode_utf8($submitted) ) };
        my @save_errors =
            ref $new_configuration eq 'HASH' ? @{ $self->library_location_errors($new_configuration) } : ();

        if (@save_errors) {
            $not_saved = $submitted;
            push @contribute_errors, { code => 'configuration_not_saved' }, @save_errors;
        } else {

            # An unparseable previous configuration just means nothing to compare against
            my $old_configuration = eval { $self->configuration } // {};

            $self->store_data( { configuration => $submitted } );

            $pending_contributions = $self->pending_contributions_for_new_itypes( { old => $old_configuration } );
        }
    } elsif ( $op eq 'cud-contribute_itypes' ) {

        my $central_server = $cgi->param('central_server');
        my @itypes         = $cgi->multi_param('itype');

        my $configuration = $self->configuration;

        if ( $central_server && any { $_ eq $central_server } $self->central_servers ) {

            # Only act on item types that are actually mapped
            @itypes = grep { $configuration->{$central_server}->{local_to_central_itype}->{$_} } @itypes;

            if (@itypes) {
                $contribute_job_id = INNReach::BackgroundJobs::ContributeItemTypes->new->enqueue(
                    {
                        central_server => $central_server,
                        itypes         => \@itypes,
                    }
                );
            } else {
                push @contribute_errors, { code => 'contribute_no_mapped_itypes', central_server => $central_server };
            }
        } else {
            push @contribute_errors, { code => 'contribute_invalid_central_server', value => $central_server };
        }
    } elsif ( $op eq 'cud-sync_agencies' ) {

        my $central_server = $cgi->param('central_server') // q{};

        if ( any { $_ eq $central_server } eval { $self->central_servers } ) {
            $agencies_tab = $central_server;

            my $result = eval { $self->sync_agencies($central_server) };
            if ( ref $result eq 'HASH' ) {
                my %count = ( created => 0, updated => 0 );
                foreach my $agencies ( values %{$result} ) {
                    $count{ $_->{status} }++ for values %{$agencies};
                }
                $agencies_synced = { central_server => $central_server, %count };
            } else {

                # The message, without where it was thrown
                my $error = "$@" =~ s/ at \S+ line \d+\.?\n?\z//r;
                push @contribute_errors,
                    { code => 'sync_agencies_failed', central_server => $central_server, value => $error };
            }
        } else {
            push @contribute_errors, { code => 'sync_agencies_invalid_central_server', value => $central_server };
        }
    }

    # Invalid YAML must not break the page, or it couldn't be fixed from here
    my $errors = eval { $self->check_configuration } // [ { code => 'configuration_not_parseable', value => "$@" } ];
    unshift @{$errors}, @contribute_errors;

    $template->param(
        errors => $errors,

        # A refused configuration goes back to the editor, so the changes are not lost
        configuration         => $not_saved // $self->retrieve_data('configuration'),
        pending_contributions => $pending_contributions,
        contribute_job_id     => $contribute_job_id,
        agencies_synced       => $agencies_synced,
        agencies_tab          => $agencies_tab,

        # Shown on each central server's 'Agencies' tab
        agencies => { map { $_ => $self->agencies( { central_server => $_ } ) } eval { $self->central_servers } },

        frameworks => [ Koha::BiblioFrameworks->search( {}, { order_by => ['frameworktext'] } )->as_list ],

        # Contribution rules are conditions on the items table
        item_columns => [ sort Koha::Database->new->schema->source('Item')->columns ],

        # Read by the form's JS. Escaped so the JSON can't close the <script> it sits in
        item_column_values => to_json( $self->item_column_values ) =~ s{</}{<\\/}gr,
    );

    $self->output_html( $template->output() );
}

=head3 new_item_type_mappings

    my $new_itypes = $plugin->new_item_type_mappings(
        {
            old => $old_configuration,
            new => $new_configuration,
        }
    );

Compares two (de-serialized) configurations and returns a hashref of central server
codes to the sorted list of local item types whose I<local_to_central_itype> mapping
appears in I<new> but not in I<old>. Central servers without new mappings are left out.

=cut

sub new_item_type_mappings {
    my ( $self, $params ) = @_;

    my $old = $params->{old} // {};
    my $new = $params->{new} // {};

    my $result = {};

    foreach my $central_server ( grep { $_ ne 'default_item_types' } keys %{$new} ) {
        next unless ref( $new->{$central_server} ) eq 'HASH';

        my $new_map = $new->{$central_server}->{local_to_central_itype} // {};
        my $old_map =
            ref( $old->{$central_server} ) eq 'HASH'
            ? $old->{$central_server}->{local_to_central_itype} // {}
            : {};

        my @added = sort grep { $new_map->{$_} && !$old_map->{$_} } keys %{$new_map};

        $result->{$central_server} = \@added
            if @added;
    }

    return $result;
}

=head3 pending_contributions_for_new_itypes

    my $pending = $plugin->pending_contributions_for_new_itypes( { old => $old_configuration } );

Compares I<old> against the currently stored configuration, and for every central
server with newly mapped item types, counts the items of those types that are pending
contribution. Returns an arrayref of hashrefs, one per central server with pending items:

    [ { central_server => 'd2ir', itypes => [ 'BK', 'DVD' ], count => 42 } ]

Returns an empty arrayref if the stored configuration can't be read.

=cut

sub pending_contributions_for_new_itypes {
    my ( $self, $params ) = @_;

    my $new_configuration = eval { $self->configuration };
    return [] unless $new_configuration;

    my $new_itypes = $self->new_item_type_mappings(
        {
            old => $params->{old},
            new => $new_configuration,
        }
    );

    my @pending;

    foreach my $central_server ( sort keys %{$new_itypes} ) {

        # ILL-generated items are never contributed, so don't offer them
        my $default_item_type = $new_configuration->{$central_server}->{default_item_type} // q{};
        my @itypes            = grep { $_ ne $default_item_type } @{ $new_itypes->{$central_server} };
        next unless @itypes;

        # Built fresh, as the cached contribution object may hold the previous configuration
        my $contribution = Koha::Plugin::Com::Theke::INNReach::Contribution->new(
            { central_server => $central_server, plugin => $self } );

        my $count = $contribution->filter_items_by_pending_contribution(
            {
                items  => Koha::Items->new,
                itypes => \@itypes,
            }
        )->count;

        push @pending,
            {
            central_server => $central_server,
            itypes         => \@itypes,
            count          => $count,
            }
            if $count;
    }

    return \@pending;
}

=head3 configuration

Accessor for the de-serialized plugin configuration

=cut

sub configuration {
    my ($self) = @_;

    my $configuration;
    my $config_data = $self->retrieve_data('configuration');

    # Return empty hashref if no configuration is set
    return {} unless defined $config_data && length($config_data);

    eval { $configuration = YAML::XS::Load( Encode::encode_utf8($config_data) ); };
    die($@) if $@;

    # Return empty hashref if configuration is not a hash
    return {} unless $configuration && ref($configuration) eq 'HASH';

    my @default_item_types;

    foreach my $centralServer ( keys %{$configuration} ) {

        # Reverse the library_to_location key
        my $library_to_location = $configuration->{$centralServer}->{library_to_location};
        $configuration->{$centralServer}->{location_to_library} = {
            map { $library_to_location->{$_}->{location} => $_ }
                keys %{$library_to_location}
        };

        # Reverse the local_to_central_patron_type key
        # A central server without patron type mappings must not break the whole configuration
        my $local_to_central_patron_type = $configuration->{$centralServer}->{local_to_central_patron_type} // {};
        my %central_to_local_patron_type = reverse %{$local_to_central_patron_type};
        $configuration->{$centralServer}->{central_to_local_patron_type} = \%central_to_local_patron_type;

        push @default_item_types, $configuration->{$centralServer}->{default_item_type}
            if exists $configuration->{$centralServer}->{default_item_type};

        $configuration->{$centralServer}->{debt_blocks_holds}        //= 1;
        $configuration->{$centralServer}->{max_debt_blocks_holds}    //= 100;
        $configuration->{$centralServer}->{expiration_blocks_holds}  //= 1;
        $configuration->{$centralServer}->{restriction_blocks_holds} //= 1;

        # Virtual items are not for loan (-1) unless a whole number is set. Koha would store
        # anything else (e.g. the old sample value '-1 | null') as 0, available for loan
        $configuration->{$centralServer}->{default_notforloan} = -1
            unless is_valid_notforloan( $configuration->{$centralServer}->{default_notforloan} );
    }

    $configuration->{default_item_types} = \@default_item_types;

    return $configuration;
}

=head3 item_column_values

    my $values = $plugin->item_column_values;

Returns a hashref with the values each I<items> column can take, for the columns
the default framework links to authorised values, libraries, item types or
classification sources. Each value is a hashref with I<value> and I<label>.
Used by the configuration form to offer the values of contribution rules.

=cut

sub item_column_values {
    my ($self) = @_;

    my $fields = Koha::MarcSubfieldStructures->search(
        {
            frameworkcode    => q{},
            kohafield        => { -like => 'items.%' },
            authorised_value => { '!='  => q{} },
        }
    );

    my $columns_info = Koha::Database->new->schema->source('Item')->columns_info;

    my %values;
    while ( my $field = $fields->next ) {
        my $column   = $field->kohafield =~ s/^items\.//r;
        my $category = $field->authorised_value;
        next unless $columns_info->{$column};

        if ( $category eq 'branches' ) {
            $values{$column} =
                [ map { { value => $_->branchcode, label => $_->branchname } }
                    Koha::Libraries->search( {}, { order_by => 'branchname' } )->as_list ];
        } elsif ( $category eq 'itemtypes' ) {
            $values{$column} =
                [ map { { value => $_->itemtype, label => $_->translated_description } }
                    Koha::ItemTypes->search_with_localization->as_list ];
        } elsif ( $category eq 'cn_source' ) {
            $values{$column} =
                [ map { { value => $_->cn_source, label => $_->description } }
                    Koha::ClassSources->search( {}, { order_by => 'description' } )->as_list ];
        } else {
            $values{$column} =
                [ map { { value => $_->authorised_value, label => $_->lib } }
                    Koha::AuthorisedValues->search( { category => $category }, { order_by => 'lib' } )->as_list ];
        }

        # Nothing to choose from: the form offers a text box instead
        unless ( @{ $values{$column} } ) {
            delete $values{$column};
            next;
        }

        # Status columns (withdrawn, itemlost...) use 0 for 'none', which isn't an authorised value
        unshift @{ $values{$column} }, { value => '0', label => 'None' }
            if $columns_info->{$column}->{data_type} =~ /int/i
            && !grep { $_->{value} eq '0' } @{ $values{$column} };
    }

    return \%values;
}

=head3 library_location_errors

    my $errors = $plugin->library_location_errors( $configuration );

Returns an arrayref of errors for I<library_to_location> location codes longer than
the 5 characters allowed, in the I<$configuration> hashref.

=cut

sub library_location_errors {
    my ( $self, $configuration ) = @_;

    my @errors;
    foreach my $central_server ( sort grep { $_ ne 'default_item_types' } keys %{$configuration} ) {
        my $server = $configuration->{$central_server};
        next unless ref $server eq 'HASH' && ref $server->{library_to_location} eq 'HASH';

        my $library_to_location = $server->{library_to_location};
        foreach my $library ( sort keys %{$library_to_location} ) {
            my $location =
                ref $library_to_location->{$library} eq 'HASH' ? $library_to_location->{$library}->{location} : undef;
            push @errors,
                {
                code           => 'library_location_too_long',
                central_server => $central_server,
                library        => $library,
                value          => $location,
                }
                if defined $location && length($location) > 5;
        }
    }

    return \@errors;
}

=head3 is_valid_notforloan

    my $valid = is_valid_notforloan( $value );

Returns whether I<$value> is a usable I<default_notforloan>: a whole number.

=cut

sub is_valid_notforloan {
    my ($value) = @_;

    return defined $value && $value =~ /^-?\d+$/;
}

=head3 borrowing_commands

Returns a BorrowingSite commands object

=cut

sub borrowing_commands {
    my ($self) = @_;

    require INNReach::Commands::BorrowingSite;
    return INNReach::Commands::BorrowingSite->new( { plugin => $self } );
}

=head3 owning_commands

Returns an OwningSite commands object

=cut

sub owning_commands {
    my ($self) = @_;

    require INNReach::Commands::OwningSite;
    return INNReach::Commands::OwningSite->new( { plugin => $self } );
}

=head3 install

Install method. Takes care of table creation and initialization if required

=cut

sub install {
    my ( $self, $args ) = @_;

    my $dbh = C4::Context->dbh;

    my $task_queue = $self->get_qualified_table_name('task_queue');

    unless ( $self->_table_exists($task_queue) ) {
        $dbh->do(
            qq{
            CREATE TABLE $task_queue (
                `id`           INT(11) NOT NULL AUTO_INCREMENT,
                `object_type`  ENUM('biblio', 'item', 'circulation', 'holds') NOT NULL DEFAULT 'biblio',
                `object_id`    INT(11) NOT NULL DEFAULT 0,
                `payload`      TEXT DEFAULT NULL,
                `action`       ENUM('create','modify','delete','renewal','checkin','checkout','fill','cancel','b_item_in_transit','b_item_received','o_cancel_request','o_final_checkin','o_item_shipped') NOT NULL DEFAULT 'modify',
                `status`       ENUM('queued','retry','success','error','skipped') NOT NULL DEFAULT 'queued',
                `attempts`     INT(11) NOT NULL DEFAULT 0,
                `last_error`   VARCHAR(191) DEFAULT NULL,
                `timestamp`    TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                `central_server` VARCHAR(10) NOT NULL,
                `run_after`    TIMESTAMP NULL DEFAULT NULL,
                PRIMARY KEY (`id`),
                KEY `status` (`status`),
                KEY `central_server` (`central_server`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
        }
        );
    }

    my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

    unless ( $self->_table_exists($agency_to_patron) ) {
        $dbh->do(
            qq{
            CREATE TABLE $agency_to_patron (
                `central_server` VARCHAR(191) NOT NULL,
                `local_server`   VARCHAR(191) NULL DEFAULT NULL,
                `agency_id`      VARCHAR(191) NOT NULL,
                `patron_id`      INT(11) NOT NULL,
                `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                PRIMARY KEY (`central_server`,`agency_id`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
        }
        );
    }

    my $contributed_biblios = $self->get_qualified_table_name('contributed_biblios');

    unless ( $self->_table_exists($contributed_biblios) ) {
        $dbh->do(
            qq{
            CREATE TABLE $contributed_biblios (
                `central_server` VARCHAR(191) NOT NULL,
                `biblio_id`      INT(11) NOT NULL,
                `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                PRIMARY KEY (`central_server`,`biblio_id`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
        }
        );
    }

    my $contributed_items = $self->get_qualified_table_name('contributed_items');

    unless ( $self->_table_exists($contributed_items) ) {
        $dbh->do(
            qq{
            CREATE TABLE $contributed_items (
                `central_server` VARCHAR(191) NOT NULL,
                `item_id`        INT(11) NOT NULL,
                `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                PRIMARY KEY (`central_server`,`item_id`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
        }
        );
    }

    return 1;
}

=head3 upgrade

Takes care of upgrading whatever is needed (table structure, new tables, information on those)

=cut

sub upgrade {
    my ( $self, $args ) = @_;

    my $dbh = C4::Context->dbh;

    my $new_version = "1.1.0";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        unless ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                CREATE TABLE $task_queue (
                    `id`           INT(11) NOT NULL AUTO_INCREMENT,
                    `object_type`  ENUM('biblio', 'item') NOT NULL DEFAULT 'biblio',
                    `object_id`    INT(11) NOT NULL DEFAULT 0,
                    `action`       ENUM('create', 'modify', 'delete') NOT NULL DEFAULT 'modify',
                    `status`       ENUM('queued', 'retry', 'success', 'error') NOT NULL DEFAULT 'queued',
                    `attempts`     INT(11) NOT NULL DEFAULT 0,
                    `timestamp`    TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (`id`),
                    KEY `status` (`status`)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "1.1.18";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        unless ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    ADD COLUMN `last_error` VARCHAR(191) DEFAULT NULL AFTER `attempts`;
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "2.1.4";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

        unless ( $self->_table_exists($agency_to_patron) ) {
            $dbh->do(
                qq{
                CREATE TABLE $agency_to_patron (
                    `central_server` VARCHAR(191) NOT NULL,
                    `local_server`   VARCHAR(191) NULL DEFAULT NULL,
                    `agency_id`      VARCHAR(191) NOT NULL,
                    `patron_id`      INT(11) NOT NULL,
                    `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (`central_server`,`agency_id`)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "2.2.6";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    ADD COLUMN    `payload` TEXT DEFAULT NULL AFTER `object_id`,
                    MODIFY COLUMN `action`  ENUM('create', 'modify', 'delete', 'renew') NOT NULL DEFAULT 'modify';
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "2.3.0";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    ADD COLUMN `central_server` VARCHAR(10) NOT NULL AFTER `timestamp`;
            }
            );
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    ADD KEY `central_server` (`central_server`);
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "2.6.12";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN `action` ENUM('create', 'modify', 'delete', 'renewal', 'checkin', 'checkout') NOT NULL DEFAULT 'modify';
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "3.3.14";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN `status` ENUM('queued', 'retry', 'success', 'error', 'skipped') NOT NULL DEFAULT 'queued';
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "3.4.0";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {
        my $contributed_biblios = $self->get_qualified_table_name('contributed_biblios');

        if ( !$self->_table_exists($contributed_biblios) ) {
            $dbh->do(
                qq{
                CREATE TABLE $contributed_biblios (
                    `central_server` VARCHAR(191) NOT NULL,
                    `biblio_id`      INT(11) NOT NULL,
                    `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (`central_server`,`biblio_id`)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
            }
            );
        }

        my $contributed_items = $self->get_qualified_table_name('contributed_items');

        if ( !$self->_table_exists($contributed_items) ) {
            $dbh->do(
                qq{
                CREATE TABLE $contributed_items (
                    `central_server` VARCHAR(191) NOT NULL,
                    `item_id`        INT(11) NOT NULL,
                    `timestamp`      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (`central_server`,`item_id`)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "3.8.1";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN `object_type` ENUM('biblio', 'item', 'circulation') NOT NULL DEFAULT 'biblio';
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "3.8.5";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN `object_type` ENUM('biblio', 'item', 'circulation', 'holds') NOT NULL DEFAULT 'biblio';
            }
            );

            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN `action` ENUM('create', 'modify', 'delete', 'renewal', 'checkin', 'checkout', 'fill', 'cancel') NOT NULL DEFAULT 'modify';
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    $new_version = "5.3.16";
    if ( Koha::Plugins::Base::_version_compare( $self->retrieve_data('__INSTALLED_VERSION__'), $new_version ) == -1 ) {

        my $task_queue = $self->get_qualified_table_name('task_queue');

        if ( $self->_table_exists($task_queue) ) {
            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    MODIFY COLUMN
                    `action` ENUM(
                        'create',
                        'modify',
                        'delete',
                        'renewal',
                        'checkin',
                        'checkout',
                        'fill',
                        'cancel',
                        'b_item_in_transit',
                        'b_item_received',
                        'o_cancel_request',
                        'o_final_checkin',
                        'o_item_shipped')
                    NOT NULL DEFAULT 'modify';
            }
            );

            $dbh->do(
                qq{
                ALTER TABLE $task_queue
                    ADD COLUMN `run_after` TIMESTAMP NULL DEFAULT NULL AFTER `central_server`;
            }
            );
        }

        $self->store_data( { '__INSTALLED_VERSION__' => $new_version } );
    }

    return 1;
}

=head3 _table_exists (helper)

Method to check if a table exists in Koha.

FIXME: Should be made available to plugins in core

=cut

sub _table_exists {
    my ( $self, $table ) = @_;
    eval {
        C4::Context->dbh->{PrintError} = 0;
        C4::Context->dbh->{RaiseError} = 1;
        C4::Context->dbh->do(qq{SELECT * FROM $table WHERE 1 = 0 });
    };
    return 1 unless $@;
    return 0;
}

=head3 notices_content

Hook that adds data for using in notices.

For I<HOLD*> letters it looks for the ILL request linked to the hold, and for
I<TRANSFERSLIP> for the active ILL request of the item being transferred. When
found, it returns the request (I<ill_request>), its attributes (e.g. I<trackingId>,
I<itemAgencyCode>) and, when the owning library is a known agency, its patron
(I<item_agency>).

=cut

sub notices_content {
    my ( $self, $params ) = @_;

    my $letter_code = $params->{letter_code} // q{};
    my $tables      = $params->{tables}      // {};

    my $ill_request;

    if ( $letter_code =~ /^HOLD/ ) {
        my $reserves = $tables->{reserves};
        my $hold_id  = ref $reserves ? $reserves->{reserve_id} : $reserves;

        $ill_request = $self->get_ill_request_from_attribute(
            {
                type  => 'hold_id',
                value => $hold_id,
            }
        ) if $hold_id;
    } elsif ( $letter_code eq 'TRANSFERSLIP' ) {
        my $items   = $tables->{items};
        my $item_id = ref $items ? $items->{itemnumber}        : $items;
        my $item    = $item_id   ? Koha::Items->find($item_id) : undef;

        $ill_request = $self->get_active_ill_request_for_item($item)
            if $item;
    }

    return {}
        unless $ill_request;

    my $result = { ill_request => $ill_request };

    my $attributes = $ill_request->extended_attributes;
    while ( my $attr = $attributes->next ) {
        $result->{ $attr->type } = $attr->value;
    }

    if ( $result->{itemAgencyCode} && $result->{centralCode} ) {
        my $patron_id = $self->get_patron_id_from_agency(
            {
                central_server => $result->{centralCode},
                agency_id      => $result->{itemAgencyCode},
            }
        );
        $result->{item_agency} = Koha::Patrons->find($patron_id)
            if $patron_id;
    }

    return $result;
}

=head3 get_active_ill_request_for_item

    my $req = $plugin->get_active_ill_request_for_item($item);

Returns the most recently updated INN-Reach ILL request for the item that isn't
finished (completed, cancelled or checked in), or undef. On the borrowing site
the item is the virtual one, linked by barcode; on the owning site it is the
requested item.

=cut

sub get_active_ill_request_for_item {
    my ( $self, $item ) = @_;

    my $finished = [ 'COMP', map { ( "O_$_", "B_$_" ) } qw(ITEM_CANCELLED ITEM_CANCELLED_BY_US ITEM_CHECKED_IN) ];

    my @requests;

    push @requests,
        $self->get_ill_requests_from_attribute( { type => 'itemBarcode', value => $item->barcode } )
        ->search( { 'me.status' => { -like => 'B\_%' } } )
        ->as_list
        if defined $item->barcode && $item->barcode ne q{};

    push @requests,
        $self->get_ill_requests_from_attribute( { type => 'itemId', value => $item->id } )
        ->search( { 'me.status' => { -like => 'O\_%' } } )
        ->as_list;

    my %finished = map  { $_ => 1 } @{$finished};
    my @active   = grep { !$_->completed && !$finished{ $_->status } } @requests;

    my ($request) = sort { $b->updated cmp $a->updated || $b->id <=> $a->id } @active;

    return $request;
}

=head3 after_biblio_action

Hook that is called on biblio modification

=cut

sub after_biblio_action {
    my ( $self, $args ) = @_;

    # Koha passes the record in 'payload' (the top-level keys were removed in 25.11)
    my $action    = $args->{action};
    my $biblio_id = $args->{payload}->{biblio_id};
    my $biblio    = $args->{payload}->{biblio};

    my $configuration   = $self->configuration;
    my @central_servers = $self->central_servers;

    foreach my $central_server (@central_servers) {

        # skip if contribution disabled
        next
            unless $configuration->{$central_server}->{contribution}->{enabled};

        my $contribution = $self->contribution($central_server);

        if ( $action eq 'create' || $action eq 'modify' ) {
            if ( $contribution->should_biblio_be_contributed( { biblio => $biblio } ) ) {
                $self->schedule_task(
                    {
                        action         => $action,
                        central_server => $central_server,
                        object_id      => $biblio_id,
                        object_type    => 'biblio',
                        status         => 'queued',
                    }
                );
            } elsif ( $contribution->is_bib_contributed( { biblio_id => $biblio_id } ) ) {

                # decontribute
                $self->schedule_task(
                    {
                        action         => 'delete',
                        central_server => $central_server,
                        object_id      => $biblio_id,
                        object_type    => 'biblio',
                        status         => 'queued',
                    }
                );
            }
        } elsif ( $action eq 'delete' ) {
            if ( $contribution->is_bib_contributed( { biblio_id => $biblio_id } ) ) {
                $self->schedule_task(
                    {
                        action         => 'delete',
                        central_server => $central_server,
                        object_id      => $biblio_id,
                        object_type    => 'biblio',
                        status         => 'queued',
                    }
                );
            }
        }
    }

    return;
}

=head3 after_item_action

Hook that is caled on item modification

=cut

sub after_item_action {
    my ( $self, $args ) = @_;

    # Koha passes the item in 'payload' (the top-level keys are deprecated)
    my $action  = $args->{action};
    my $item_id = $args->{payload}->{item_id};
    my $item    = $args->{payload}->{item};

    my $configuration   = $self->configuration;
    my @central_servers = $self->central_servers;

    foreach my $central_server (@central_servers) {

        # skip if contribution disabled
        next
            unless $configuration->{$central_server}->{contribution}->{enabled};

        my $contribution = $self->contribution($central_server);

        if ( $action ne 'delete' ) {

            my $item_type = $item->itype;

            # We don't contribute ILL-generated items
            next
                if $item_type eq $configuration->{$central_server}->{default_item_type};

            if ( $contribution->should_item_be_contributed( { item => $item } ) ) {

                # Skip if item type is not mapped
                if ( !exists $configuration->{$central_server}->{local_to_central_itype}->{$item_type} ) {
                    $self->innreach_warn("No 'local_to_central_itype' mapping for $item_type ($central_server)");
                    next;
                }

                $self->schedule_task(
                    {
                        action         => $action,
                        central_server => $central_server,
                        object_id      => $item_id,
                        object_type    => 'item',
                        status         => 'queued',
                    }
                );
            } elsif ( $contribution->is_item_contributed( { item_id => $item_id } ) ) {

                # Item was contributed but no longer matches the contribution rules - schedule de-contribution
                $self->schedule_task(
                    {
                        action         => 'delete',
                        central_server => $central_server,
                        object_id      => $item_id,
                        object_type    => 'item',
                        status         => 'queued',
                    }
                );

                # Do it after inserting the item de-contribution
                $self->_schedule_empty_biblio_decontribution(
                    { central_server => $central_server, biblio_id => $item->biblionumber } );
            }
        } else {

            # Handle delete action
            $self->schedule_task(
                {
                    action         => $action,
                    central_server => $central_server,
                    object_id      => $item_id,
                    object_type    => 'item',
                    status         => 'queued',
                }
            );

            # Do it after inserting the item de-contribution
            $self->_schedule_empty_biblio_decontribution(
                { central_server => $central_server, biblio_id => $item->biblionumber } );
        }
    }

    return;
}

=head3 _schedule_empty_biblio_decontribution

    $self->_schedule_empty_biblio_decontribution(
        {
            central_server => $central_server,
            biblio_id      => $biblio_id,
        }
    );

Schedules the de-contribution of a contributed record that has no contributable items
left, unless I<exclude_empty_biblios> is disabled for the central server. Used when an
item is de-contributed.

=cut

sub _schedule_empty_biblio_decontribution {
    my ( $self, $params ) = @_;

    my $central_server = $params->{central_server};
    my $contribution   = $self->contribution($central_server);

    return unless $contribution->exclude_empty_biblios;

    my $biblio = Koha::Biblios->find( $params->{biblio_id} );

    return
           unless $biblio
        && $contribution->filter_items_by_contributable( { items => $biblio->items } )->count == 0
        && $contribution->is_bib_contributed( { biblio_id => $biblio->id } );

    $self->schedule_task(
        {
            action         => 'delete',
            central_server => $central_server,
            object_id      => $biblio->id,
            object_type    => 'biblio',
            status         => 'queued',
        }
    );

    return;
}

=head3 after_circ_action

Hook that is caled on circulation actions

Note: Koha updates item statuses on circulation, so circulation updates on items
are notified by the I<after_item_action> hook.

So far, only renewals of ILL-linked items are taken care of here.

=cut

sub after_circ_action {
    my ( $self, $params ) = @_;

    my $action   = $params->{action};
    my $checkout = $params->{payload}->{checkout};

    my $req;

    if ( $action eq 'checkout' )
    {    # we don't have a checkout_id yet. the item has been created by itemshipped so query using the barcode
         # this only applies to the borrowing side. On the lending side all the workflow is handled
         # within the hold cancel/fill actions, which trigger plain cancellation or setting the status as
         # O_ITEM_SHIPPED and generating the checkout right after, inside the same transaction.
        $req = $self->get_ill_requests_from_attribute(
            {
                type  => 'itemBarcode',
                value => $checkout->item->barcode,
            }
        )->search(
            { 'me.status' => [ 'B_ITEM_RECEIVED', 'B_ITEM_RECALLED' ] },
            { order_by    => { '-desc' => 'updated' }, rows => 1, }
        )->single;
    } else {
        $req = $self->get_ill_request_from_attribute(
            {
                type  => 'checkout_id',
                value => $checkout->id,
            }
        );
    }

    return
        unless $req;

    my $configuration  = $self->configuration;
    my $central_server = $self->get_req_central_server($req);

    if ( $action eq 'renewal' ) {
        $params->{payload}->{date_due} = $params->{payload}->{checkout}->date_due;
        $self->schedule_task(
            {
                action         => $action,
                central_server => $central_server,
                object_id      => $checkout->item->id,
                object_type    => 'item',
                payload        => encode_json( $params->{payload} ),
                status         => 'queued',
            }
        );
    } elsif ( $action eq 'checkin' ) {

        if (
            any { $req->status eq $_ }
            qw(O_ITEM_CANCELLED
            O_ITEM_CANCELLED_BY_US
            O_ITEM_CLAIMED_RETURNED
            O_ITEM_IN_TRANSIT
            O_ITEM_RETURN_UNCIRCULATED
            O_ITEM_RECEIVED_DESTINATION)
            )
        {
            INNReach::BackgroundJobs::OwningSite::FinalCheckin->new->enqueue(
                {
                    ill_request_id => $req->id,
                }
            ) if $configuration->{$central_server}->{lending}->{automatic_final_checkin};
        } elsif ( any { $req->status eq $_ } qw{B_ITEM_RECEIVED B_ITEM_RECALLED} ) {
            INNReach::BackgroundJobs::BorrowingSite::ItemInTransit->new->enqueue(
                {
                    ill_request_id => $req->id,
                }
            ) if $configuration->{$central_server}->{borrowing}->{automatic_item_in_transit};
        } elsif ( $req->status eq 'O_ITEM_SHIPPED' ) {

            # The item has been shipped to the borrowing library, so it can't be here:
            # this is a mistaken checkin (e.g. scanned again at the returns desk). Check it
            # out again, so the item doesn't show as available while it is away.
            my $new_checkout = $self->add_issue(
                {
                    patron   => $req->patron,
                    barcode  => $checkout->item->barcode,
                    date_due => $checkout->date_due,
                }
            );
            $self->add_or_update_attributes(
                {
                    request    => $req,
                    attributes => { checkout_id => $new_checkout->id }
                }
            );
            $self->innreach_warn(
                sprintf(
                    "Item %s was checked in while shipped for ILL request %s (O_ITEM_SHIPPED), checked out again to patron %s",
                    $checkout->itemnumber, $req->id, $req->borrowernumber
                )
            );

            # Checking it out again closed any transfer the checkin started (e.g. back home).
            # From Koha 26.11 the checkin page offers to confirm the checkin's transfer, which
            # fails now that the item is checked out: tell it there is none
            my $checkin = $params->{payload}->{checkin};
            $checkin->transfer_id(undef)->store
                if $checkin && $checkin->transfer_id;
        }
    } elsif ( $action eq 'checkout' ) {
        if ( any { $req->status eq $_ } qw{B_ITEM_RECEIVED} ) {
            $self->add_or_update_attributes(
                {
                    request    => $req,
                    attributes => { checkout_id => $checkout->id }
                }
            );
        }
    }

    return;
}

=head3 after_hold_action

Hook that is caled on holds-related actions

=cut

sub after_hold_action {
    my ( $self, $params ) = @_;

    my $action = $params->{action};

    my $payload = $params->{payload};
    my $hold    = $payload->{hold};

    # For any hold action that changes item availability, update contributed items
    if ( $action eq 'fill' || $action eq 'waiting' || $action eq 'cancel' ) {
        $self->_update_contributed_item_for_hold($hold);
    }

    my $req = $self->get_ill_request_from_attribute(
        {
            type  => 'hold_id',
            value => $hold->id,
        }
    );

    # skip actions if this is not an ILL request
    return
        unless $req;

    my $configuration  = $self->configuration;
    my $central_server = $self->get_req_central_server($req);

    if ( $req->status =~ /^O_/ ) {
        if ( $action eq 'fill' || $action eq 'waiting' || $action eq 'transfer' ) {

            if ( $req->status eq 'O_ITEM_REQUESTED' ) {

                INNReach::BackgroundJobs::OwningSite::ItemShipped->new->enqueue(
                    {
                        ill_request_id => $req->id,
                    }
                ) if $configuration->{$central_server}->{lending}->{automatic_item_shipped};
            }
        } elsif ( $action eq 'cancel' ) {

            if ( $req->status eq 'O_ITEM_REQUESTED' ) {

                INNReach::BackgroundJobs::OwningSite::CancelRequest->new->enqueue(
                    {
                        ill_request_id => $req->id,
                    }
                );
            }
        }
    } elsif ( $req->status =~ /^B_/ ) {
        if ( $action eq 'fill' || $action eq 'waiting' || $action eq 'transfer' ) {
            if ( $req->status eq 'B_ITEM_SHIPPED' ) {

                INNReach::BackgroundJobs::BorrowingSite::ItemReceived->new->enqueue(
                    {
                        ill_request_id => $req->id,
                    }
                ) if $configuration->{$central_server}->{borrowing}->{automatic_item_receive};
            }
        } elsif ( $action eq 'cancel' ) {

            # The patron didn't pick up the item: send it back uncirculated
            if (   $req->status eq 'B_ITEM_RECEIVED'
                && $hold->found
                && $hold->found eq 'W' )
            {
                INNReach::BackgroundJobs::BorrowingSite::ReturnUncirculated->new->enqueue(
                    {
                        ill_request_id => $req->id,
                    }
                ) if $configuration->{$central_server}->{borrowing}->{automatic_return_uncirculated};
            }
        }
    }

    return;
}

=head3 _update_contributed_item_for_hold

    $self->_update_contributed_item_for_hold($hold);

Queues an item modify task for each central server where the hold's item
is contributed. Called from C<after_hold_action> so the central server
gets updated availability when a hold is filled, set to waiting, or
cancelled.

=cut

sub _update_contributed_item_for_hold {
    my ( $self, $hold ) = @_;

    my $item_id = $hold->itemnumber;
    return unless $item_id;

    my $configuration   = $self->configuration;
    my @central_servers = $self->central_servers;

    for my $central_server (@central_servers) {
        next unless $configuration->{$central_server}->{contribution}->{enabled};

        my $contribution = $self->contribution($central_server);
        next unless $contribution->is_item_contributed( { item_id => $item_id } );

        $self->schedule_task(
            {
                action         => 'modify',
                central_server => $central_server,
                object_id      => $item_id,
                object_type    => 'item',
            }
        );
    }
}

=head3 schedule_task

    $plugin->schedule_task(
        {
            action         => $action,
            central_server => $central_server,
            object_type    => $object_type,
            object_id      => $object->id
        }
    );

Method for adding tasks to the queue

=cut

sub schedule_task {
    my ( $self, $params ) = @_;

    my @mandatory_params = qw(action central_server object_type object_id);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $params->{$param};
    }

    my $action         = $params->{action};
    my $central_server = $params->{central_server};
    my $object_type    = $params->{object_type};
    my $object_id      = $params->{object_id};
    my $payload        = $params->{payload};

    $payload = ""
        unless $payload;

    my $task_queue = $self->get_qualified_table_name('task_queue');

    C4::Context->dbh->do(
        qq{
        INSERT INTO $task_queue
            (  central_server,     object_type,   object_id,   action,   status,  attempts,  payload )
        VALUES
            ( '$central_server', '$object_type', $object_id, '$action', 'queued',        0, '$payload' );
    }
    );

    return $self;
}

=head3 api_routes

Method that returns the API routes to be merged into Koha's

=cut

sub api_routes {
    my ( $self, $args ) = @_;

    my $spec_str = $self->mbf_read('openapi.json');
    my $spec     = decode_json($spec_str);

    return $spec;
}

=head3 api_namespace

Method that returns the namespace for the plugin API to be put on

=cut

sub api_namespace {
    my ($self) = @_;

    return 'innreach';
}

=head3 background_tasks

Plugin hook used to register new background_job types

=cut

sub background_tasks {
    return {
        b_item_in_transit     => 'INNReach::BackgroundJobs::BorrowingSite::ItemInTransit',
        b_item_received       => 'INNReach::BackgroundJobs::BorrowingSite::ItemReceived',
        b_return_uncirculated => 'INNReach::BackgroundJobs::BorrowingSite::ReturnUncirculated',
        contribute_itypes     => 'INNReach::BackgroundJobs::ContributeItemTypes',
        o_cancel_request      => 'INNReach::BackgroundJobs::OwningSite::CancelRequest',
        o_final_checkin       => 'INNReach::BackgroundJobs::OwningSite::FinalCheckin',
        o_item_shipped        => 'INNReach::BackgroundJobs::OwningSite::ItemShipped',
    };
}

=head3 template_include_paths

Plugin hook used to register paths to find templates

=cut

sub template_include_paths {
    my ($self) = @_;

    return [
        $self->mbf_path('templates'),
    ];
}

=head3 cronjob_nightly

Plugin hook for running nightly tasks

=cut

sub cronjob_nightly {
    my ($self) = @_;

    foreach my $central_server ( $self->central_servers ) {
        $self->sync_agencies($central_server);
    }
}

=head2 Business methods

=head3 generate_patron_for_agency

    my $patron = $plugin->generate_patron_for_agency(
        {
            central_server => $central_server,
            local_server   => $local_server,
            agency_id      => $agency_id,
            description    => $description
        }
    );

Generates a patron representing a library in the consortia that might make
material requests (borrowing site). It is used on the circulation workflow to
place a hold on the requested items.

=cut

sub generate_patron_for_agency {
    my ( $self, $args ) = @_;

    my @mandatory_params = qw(central_server local_server description agency_id);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $args->{$param};
    }

    my $central_server = $args->{central_server};
    my $local_server   = $args->{local_server};
    my $description    = $args->{description};
    my $agency_id      = $args->{agency_id};

    my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

    my $library_id    = $self->configuration->{$central_server}->{partners_library_id};
    my $category_code = $self->configuration->{$central_server}->{partners_category}
        // C4::Context->config("interlibrary_loans")->{partner_code};

    my $patron;

    Koha::Database->schema->txn_do(
        sub {
            $patron = Koha::Patron->new(
                {
                    branchcode   => $library_id,
                    categorycode => $category_code,
                    surname      => $self->gen_patron_description(
                        {
                            central_server => $central_server,
                            local_server   => $local_server,
                            description    => $description,
                            agency_id      => $agency_id
                        }
                    ),
                    cardnumber => $self->gen_cardnumber(
                        {
                            central_server => $central_server,
                            local_server   => $local_server,
                            description    => $description,
                            agency_id      => $agency_id
                        }
                    )
                }
            )->store;

            my $patron_id = $patron->borrowernumber;

            my $dbh = C4::Context->dbh;
            my $sth = $dbh->prepare(
                qq{
            INSERT INTO $agency_to_patron
              ( central_server, local_server, agency_id, patron_id )
            VALUES
              ( '$central_server', '$local_server', '$agency_id', '$patron_id' );
        }
            );

            $sth->execute();
        }
    );

    return $patron;
}

=head3 update_patron_for_agency

    my $patron = $plugin->update_patron_for_agency(
        {
            central_server => $central_server,
            local_server   => $local_server,
            agency_id      => $agency_id,
            description    => $description
        }
    );

Updates a patron representing a library in the consortia that might make
material requests (borrowing site). It is used by cronjobs to keep things up
to date if there are changes on the central server info.

See: scripts/sync_agencies.pl

=cut

sub update_patron_for_agency {
    my ( $self, $args ) = @_;

    my $central_server = $args->{central_server};
    my $local_server   = $args->{local_server};
    my $description    = $args->{description};
    my $agency_id      = $args->{agency_id};

    my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

    my $library_id    = $self->configuration->{$central_server}->{partners_library_id};
    my $category_code = C4::Context->config("interlibrary_loans")->{partner_code};

    my $patron;

    Koha::Database->schema->txn_do(
        sub {

            my $patron_id = $self->get_patron_id_from_agency(
                {
                    central_server => $central_server,
                    agency_id      => $agency_id
                }
            );

            $patron = Koha::Patrons->find($patron_id);
            $patron->set(
                {
                    surname => $self->gen_patron_description(
                        {
                            central_server => $central_server,
                            local_server   => $local_server,
                            description    => $description,
                            agency_id      => $agency_id
                        }
                    ),
                    cardnumber => $self->gen_cardnumber(
                        {
                            central_server => $central_server,
                            local_server   => $local_server,
                            description    => $description,
                            agency_id      => $agency_id
                        }
                    )
                }
            )->store;
        }
    );

    return $patron;
}

=head3 get_patron_id_from_agency

    my $patron_id = $plugin->get_patron_id_from_agency(
        {
            central_server => $central_server,
            agency_id      => $agency_id
        }
    );

Given an agency_id (which usually comes in the patronAgencyCode attribute on the itemhold request)
and a central_server code, it returns Koha's patron id so the hold request can be correctly assigned.

=cut

sub get_patron_id_from_agency {
    my ( $self, $args ) = @_;

    my $central_server = $args->{central_server};
    my $agency_id      = $args->{agency_id};

    my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');
    my $dbh              = C4::Context->dbh;
    my $sth              = $dbh->prepare(
        qq{
        SELECT patron_id
        FROM   $agency_to_patron
        WHERE  agency_id=? AND central_server=?
    }
    );

    # Bound, as the agency code can come from central (e.g. itemAgencyCode)
    $sth->execute( $agency_id, $central_server );
    my $result = $sth->fetchrow_hashref;

    unless ($result) {
        return;
    }

    return $result->{patron_id};
}

=head3 gen_patron_description

    my $patron_description = $plugin->gen_patron_description(
        {
            central_server => $central_server,
            local_server   => $local_server,
            description    => $description,
            agency_id      => $agency_id
        }
    );

This method encapsulates patron description generation based on the provided information.
The idea is that any change on this regard should happen on a single place.

=cut

sub gen_patron_description {
    my ( $self, $args ) = @_;

    my $central_server = $args->{central_server};
    my $local_server   = $args->{local_server};
    my $description    = $args->{description};
    my $agency_id      = $args->{agency_id};

    return "$description ($agency_id)";
}

=head3 gen_cardnumber

    my $cardnumber = $plugin->gen_cardnumber(
        {
            central_server => $central_server,
            local_server   => $local_server,
            description    => $description,
            agency_id      => $agency_id
        }
    );

This method encapsulates patron description generation based on the provided information.
The idea is that any change on this regard should happen on a single place.

=cut

sub gen_cardnumber {
    my ( $self, $args ) = @_;

    my $central_server = $args->{central_server};
    my $local_server   = $args->{local_server};
    my $description    = $args->{description};
    my $agency_id      = $args->{agency_id};

    return 'ILL_' . $central_server . '_' . $agency_id;
}

=head3 central_servers

    my @central_servers = $self->central_servers;

=cut

sub central_servers {
    my ($self) = @_;

    my $configuration = $self->configuration;

    if ( defined $configuration ) {
        return grep { $_ ne 'default_item_types' } keys %{$configuration};
    }

    return ();
}

=head3 get_ill_request_from_biblio_id

This method retrieves the ILL request using a biblio_id.

=cut

sub get_ill_request_from_biblio_id {
    my ( $self, $args ) = @_;

    my $biblio_id = $args->{biblio_id};

    unless ($biblio_id) {
        INNReach::Ill::UnknownBiblioId->throw( biblio_id => $biblio_id );
    }

    my $reqs = $self->get_ill_rs()->search( { biblio_id => $biblio_id } );

    if ( $reqs->count > 1 ) {
        $self->innreach_warn("More than one ILL request for biblio_id ($biblio_id). Beware!");
    }

    return unless $reqs->count > 0;

    my $req = $reqs->next;

    return $req;
}

=head3 get_ill_request

This method retrieves the ILL request using the I<trackingId> and
I<centralCode> attributes.

=cut

sub get_ill_request {
    my ( $self, $args ) = @_;

    my $trackingId  = $args->{trackingId};
    my $centralCode = $args->{centralCode};

    # Get/validate the request
    my $dbh = C4::Context->dbh;
    my $sth = $dbh->prepare(
        qq{
        SELECT * FROM illrequestattributes AS ra_a
        INNER JOIN    illrequestattributes AS ra_b
        ON ra_a.illrequest_id=ra_b.illrequest_id AND
          (ra_a.type='trackingId'  AND ra_a.value='$trackingId') AND
          (ra_b.type='centralCode' AND ra_b.value='$centralCode');
    }
    );

    $sth->execute();
    my $result = $sth->fetchrow_hashref;

    my $req;

    $req = $self->get_ill_rs->find( $result->{illrequest_id} )
        if $result->{illrequest_id};

    return $req;
}

=head3 get_ua

This method retrieves a user agent to contact a central server.

=cut

sub get_ua {
    my ( $self, $central_server ) = @_;

    my $configuration = $self->configuration->{$central_server};

    unless ( $self->{_oauth2}->{$central_server} ) {
        $self->{_oauth2}->{$central_server} = Koha::Plugin::Com::Theke::INNReach::OAuth2->new(
            {
                client_id          => $configuration->{client_id},
                client_secret      => $configuration->{client_secret},
                api_base_url       => $configuration->{api_base_url},
                api_token_base_url => $configuration->{api_token_base_url},
                local_server_code  => $configuration->{localServerCode},
                debug_requests     => $configuration->{debug_requests},
            }
        );
    }

    return $self->{_oauth2}->{$central_server};
}

=head3 debug_mode

    if ( $self->debug_mode($central_server) ) { ... }

This method tells if debug mode is enabled/configured for the specified I<$central_server>.

Defaults to B<0> if not specified in the configuration YAML.

=cut

sub debug_mode {
    my ( $self, $central_server ) = @_;

    return $self->configuration->{$central_server}->{debug_mode} ? 1 : 0;
}

=head3 contribution

    my $contribution = $plugin->contribution($central_server);

This method retrieves a I<Koha::Plugin::Com::Theke::INNReach::Contribution> object for the passed
I<$central_server>

=cut

sub contribution {
    my ( $self, $central_server ) = @_;

    unless ( $self->{_contribution}->{$central_server} ) {
        $self->{_contribution}->{$central_server} = Koha::Plugin::Com::Theke::INNReach::Contribution->new(
            { central_server => $central_server, plugin => $self } );
    }

    return $self->{_contribution}->{$central_server};
}

=head3 get_req_central_server

This method returns the central server code a Koha::ILL::Request is linked to.

=cut

sub get_req_central_server {
    my ( $self, $req ) = @_;

    my $attr = $req->extended_attributes->find( { type => 'centralCode' } );

    return $attr->value
        if $attr;

    return;
}

=head2 Wrappers for Koha functions

This methods deal with changes to the ABI of the underlying methods
across different Koha versions.

=head3 add_issue

    my $checkout = $plugin->add_issue(
        {
            patron  => $patron,
            barcode => $barcode
        }
    );

Wrapper for I<C4::Circulation::AddIssue>.

Parameters:

=over

=item B<patron>: a I<Koha::Patron> object.

=item B<barcode>: a I<string> containing an item barcode.

=item B<date_due>: (optional) the due date, calculated from the circulation rules if not passed.

=back

=cut

sub add_issue {
    my ( $self, $params ) = @_;

    my @mandatory_params = qw(barcode patron);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $params->{$param};
    }

    return AddIssue( $params->{patron}, $params->{barcode}, $params->{date_due} );
}

=head3 add_return

    $plugin->add_return( { barcode => $barcode } );

Wrapper for I<C4::Circulation::AddReturn>. The return value is the
same as C4::Circulation::AddReturn.

Parameters:

=over

=item B<barcode>: a I<string> containing an item barcode.

=back

=cut

sub add_return {
    my ( $self, $params ) = @_;

    my @mandatory_params = qw(barcode);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $params->{$param};
    }

    return AddReturn( $params->{barcode} );
}

=head3 add_hold

    my $hold_id = $plugin->add_hold(
        {
            library_id => $library_id,
            patron_id  => $patron_id,
            biblio_id  => $biblio_id,
            notes      => $notes,
            item_id    => $item_id,
        }
    );

Wrapper for I<C4::Reserves::AddReserve>.

Parameters: all AddReserve parameters

=cut

sub add_hold {
    my ( $self, $params ) = @_;

    my @mandatory_params = qw(library_id patron_id biblio_id item_id);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $params->{$param};
    }

    return AddReserve(
        {
            branchcode       => $params->{library_id},
            borrowernumber   => $params->{patron_id},
            biblionumber     => $params->{biblio_id},
            priority         => 1,
            reservation_date => undef,
            expiration_date  => undef,
            notes            => $params->{notes} // 'Placed by ILL',
            title            => '',
            itemnumber       => $params->{item_id},
            found            => undef,
            itemtype         => undef
        }
    );
}

=head3 get_ill_rs

    my $ill_rs = $self->get_ill_rs;

Returns a I<Koha::ILL::Requests> resultset.

=cut

sub get_ill_rs {
    my ($self) = @_;

    require Koha::ILL::Requests;
    return Koha::ILL::Requests->new;
}

=head3 new_ill_request

    my $req = $self->new_ill_request( $params );

Returns a new I<Koha::ILL::Request> object.

=cut

sub new_ill_request {
    my ( $self, $params ) = @_;

    require Koha::ILL::Request;
    return Koha::ILL::Request->new($params);
}

=head3 new_ill_request_attr

    my $req = $self->new_ill_request_attr( $params );

Returns a new I<Koha::ILL::Request::Attribute> object.

=cut

sub new_ill_request_attr {
    my ( $self, $params ) = @_;

    require Koha::ILL::Request::Attribute;
    return Koha::ILL::Request::Attribute->new($params);
}

=head3 check_configuration

    my $errors = $self->check_configuration;

Returns a reference to a list of errors found in configuration.

=cut

sub check_configuration {
    my ($self) = @_;

    my @errors;

    my $configuration   = $self->configuration;
    my @central_servers = grep { $_ ne 'default_item_types' } keys %{$configuration};

    # configuration() replaces an invalid default_notforloan, so check the stored value
    my $stored = @central_servers ? YAML::XS::Load( Encode::encode_utf8( $self->retrieve_data('configuration') ) ) : {};
    foreach my $central_server (@central_servers) {
        my $notforloan = $stored->{$central_server}->{default_notforloan};
        push @errors,
            {
            code           => 'invalid_default_notforloan',
            value          => $notforloan,
            central_server => $central_server,
            }
            if defined $notforloan && !is_valid_notforloan($notforloan);
    }

    foreach my $central_server (@central_servers) {
        push @errors,
            {
            code  => 'undefined_partners_library_id',
            value => $configuration->{$central_server}->{partners_library_id}, central_server => $central_server
            }
            unless Koha::Libraries->find( $configuration->{$central_server}->{partners_library_id} );
    }

    foreach my $central_server (@central_servers) {
        push @errors,
            {
            code  => 'undefined_partners_category',
            value => $configuration->{$central_server}->{partners_category}, central_server => $central_server
            }
            unless Koha::Patron::Categories->find( $configuration->{$central_server}->{partners_category} );
    }

    push @errors, @{ $self->library_location_errors($configuration) };

    foreach my $central_server (@central_servers) {
        my $library_to_location = $configuration->{$central_server}->{library_to_location};
        foreach my $key ( keys %{$library_to_location} ) {

            # do we have a location code?
            push @errors,
                {
                code           => 'library_missing_location',
                central_server => $central_server,
                library        => $key,
                }
                unless $library_to_location->{$key}->{location};

            # do we have a description?
            push @errors,
                {
                code           => 'library_missing_description',
                central_server => $central_server,
                library        => $key,
                }
                unless $library_to_location->{$key}->{description};
        }
    }

    push @errors, { code => 'ILLModule_disabled' }
        unless C4::Context->preference('ILLModule');

    push @errors, { code => 'CirculateILL_enabled' }
        if C4::Context->preference('CirculateILL');

    push @errors, @{ $self->_check_anonymization_setup( { central_servers => \@central_servers } ) };

    return \@errors;
}

=head3 _check_anonymization_setup

    my $errors = $self->_check_anonymization_setup( { central_servers => \@central_servers } );

Checks the patron anonymization setup, and returns an arrayref of errors.

Koha anonymizes checkouts and holds for patrons whose privacy is set to 'never'
(I<borrowers.privacy> = 2), and treats a failure to anonymize as fatal: the
surrounding transaction is rolled back. That aborts checkins and hold transitions,
and takes any work our hooks did in that transaction down with it.

So a broken B<AnonymousPatron> only bites once some patron actually has privacy set
to 'never'. We report it when that is the case, and separately flag partner
categories that hand every virtual ILL patron a 'never' default.

=cut

sub _check_anonymization_setup {
    my ( $self, $params ) = @_;

    my @central_servers = @{ $params->{central_servers} };
    my $configuration   = $self->configuration;

    my @errors;

    my $anonymization_used = Koha::Patrons->search( { privacy => 2 }, { rows => 1 } )->single ? 1 : 0;

    foreach my $central_server (@central_servers) {
        my $category = Koha::Patron::Categories->find( $configuration->{$central_server}->{partners_category} );

        next unless $category;
        next unless ( $category->default_privacy // q{} ) eq 'never';

        $anonymization_used = 1;

        push @errors,
            {
            code           => 'partners_category_privacy_never',
            central_server => $central_server,
            value          => $category->categorycode,
            };
    }

    return \@errors
        unless $anonymization_used;

    my $anonymous_patron = C4::Context->preference('AnonymousPatron');

    if ( !$anonymous_patron ) {
        push @errors, { code => 'anonymous_patron_not_set' };
    } elsif ( !Koha::Patrons->find($anonymous_patron) ) {
        push @errors, { code => 'anonymous_patron_not_found', value => $anonymous_patron };
    }

    return \@errors;
}

=head3 sync_agencies

    my $result = $self->sync_agencies;

Syncs server agencies with the current patron's database. Returns a hashref
with the following structure:

    {
        localCode_1 => {
            agencyCode_1 => {
                description    => "The agency name",
                current_status => no_entry|entry_exists|invalid_entry,
                status         => created|updated
            },
            ...
        },
        ...
    }

=cut

sub sync_agencies {
    my ( $self, $central_server ) = @_;

    my $response = $self->contribution($central_server)->get_agencies_list();

    my $result = {};

    foreach my $server ( @{$response} ) {
        my $local_server = $server->{localCode};
        my $agency_list  = $server->{agencyList};

        foreach my $agency ( @{$agency_list} ) {

            my $agency_id   = $agency->{agencyCode};
            my $description = $agency->{description};

            $result->{$local_server}->{$agency_id}->{description} = $description;

            my $patron_id = $self->get_patron_id_from_agency(
                {
                    central_server => $central_server,
                    agency_id      => $agency_id,
                }
            );

            my $patron;

            $result->{$local_server}->{$agency_id}->{current_status} = 'no_entry';

            if ($patron_id) {
                $result->{$local_server}->{$agency_id}->{current_status} = 'entry_exists';
                $patron = Koha::Patrons->find($patron_id);
            }

            if ( $patron_id && !$patron ) {

                # cleanup needed!
                $self->innreach_warn(
                    "There is a 'agency_to_patron' entry for '$agency_id', but the patron is not present on the DB!");
                my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

                my $sth = C4::Context->dbh->prepare(
                    qq{
                    DELETE FROM $agency_to_patron
                    WHERE patron_id='$patron_id';
                }
                );

                $sth->execute();
                $result->{$local_server}->{$agency_id}->{current_status} = 'invalid_entry';
            }

            if ($patron) {

                # Update description
                $self->update_patron_for_agency(
                    {
                        agency_id      => $agency_id,
                        description    => $description,
                        local_server   => $local_server,
                        central_server => $central_server
                    }
                );
                $result->{$local_server}->{$agency_id}->{status} = 'updated';
            } else {

                # Create it
                $self->generate_patron_for_agency(
                    {
                        agency_id      => $agency_id,
                        description    => $description,
                        local_server   => $local_server,
                        central_server => $central_server
                    }
                );
                $result->{$local_server}->{$agency_id}->{status} = 'created';
            }
        }
    }

    return $result;
}

=head3 agencies

    my $agencies = $plugin->agencies( { central_server => $central_server } );

Returns the agencies of I<central_server> recorded in the I<agency_to_patron> table
(see L</sync_agencies>), sorted by local server and agency code. Each one is a hashref
with I<local_server>, I<agency_id>, I<patron_id> and I<patron>, the Koha::Patron
the agency maps to (undef if the patron no longer exists).

=cut

sub agencies {
    my ( $self, $args ) = @_;

    my $agency_to_patron = $self->get_qualified_table_name('agency_to_patron');

    my $rows = C4::Context->dbh->selectall_arrayref(
        qq{
        SELECT local_server, agency_id, patron_id
        FROM   $agency_to_patron
        WHERE  central_server=?
        ORDER BY local_server, agency_id
    }, { Slice => {} }, $args->{central_server}
    );

    $_->{patron} = Koha::Patrons->find( $_->{patron_id} ) for @{$rows};

    return $rows;
}

=head3 get_ill_request_from_attribute

    my $req = $plugin->get_ill_request_from_attribute(
        {
            type  => $type,
            value => $value
        }
    );

Retrieve an ILL request using some attribute.

=cut

sub get_ill_request_from_attribute {
    my ( $self, $args ) = @_;

    my @mandatory_params = qw(type value);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $args->{$param};
    }

    my $type  = $args->{type};
    my $value = $args->{value};

    my $requests_rs = $self->get_ill_rs()->search(
        {
            'illrequestattributes.type'  => $type,
            'illrequestattributes.value' => $value,
            'me.backend'                 => 'INNReach',
        },
        { join => ['illrequestattributes'] }
    );

    my $count = $requests_rs->count;

    $self->innreach_warn("more than one result searching requests with type='$type' value='$value'")
        if $count > 1;

    return $requests_rs->next
        if $count > 0;
}

=head3 get_ill_requests_from_attribute

    my $reqs = $plugin->get_ill_requests_from_attribute(
        {
            type  => $type,
            value => $value
        }
    );

Retrieve all ILL requests for the I<INNReach> backend with extended attributes
matching the passed parameters.

=cut

sub get_ill_requests_from_attribute {
    my ( $self, $args ) = @_;

    my @mandatory_params = qw(type value);
    foreach my $param (@mandatory_params) {
        INNReach::Ill::MissingParameter->throw( param => $param )
            unless exists $args->{$param};
    }

    my $type  = $args->{type};
    my $value = $args->{value};

    return $self->get_ill_rs()->search(
        {
            'illrequestattributes.type'  => $type,
            'illrequestattributes.value' => $value,
            'me.backend'                 => 'INNReach',
        },
        { join => ['illrequestattributes'] }
    );
}

=head3 add_or_update_attributes

    $plugin->add_or_update_attributes(
        {
            request    => $request,
            attributes => {
                $type_1 => $value_1,
                $type_2 => $value_2,
                ...
            },
        }
    );

Takes care of updating or adding attributes if they don't already exist.

=cut

sub add_or_update_attributes {
    my ( $self, $params ) = @_;

    my $request    = $params->{request};
    my $attributes = $params->{attributes};

    Koha::Database->new->schema->txn_do(
        sub {
            while ( my ( $type, $value ) = each %{$attributes} ) {

                my $attr = $request->extended_attributes->find( { type => $type } );

                if ($attr) {    # update
                    warn "ERROR: Attempt to set 'undef' for attribute of type '$type'"
                        unless defined $value;

                    if ( $attr->value ne $value ) {
                        $attr->update( { value => $value, } );
                    }
                } else {        # new
                    $attr = $self->new_ill_request_attr(
                        {
                            illrequest_id => $request->id,
                            type          => $type,
                            value         => $value,
                        }
                    )->store;
                }
            }
        }
    );

    return;
}

=head3 innreach_warn

Helper method for logging warnings for the INN-Reach plugin homogeneously.

=cut

sub innreach_warn {
    my ( $self, $warning ) = @_;

    warn "innreach_plugin_warn: $warning";
}

1;
