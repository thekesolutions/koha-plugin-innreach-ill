#!/usr/bin/env perl

# Copyright 2026 Theke Solutions
#
# This file is part of The INNReach plugin.
#
# The INNReach plugin is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# The INNReach plugin is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with The INNReach plugin; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use Test::More tests => 3;

use C4::Context;
use CGI;
use Test::MockModule;
use Test::MockObject;
use Koha::Database;
use Koha::Patrons;

use t::lib::TestBuilder;
use t::lib::Mocks;
use t::lib::Mocks::INNReach;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

subtest 'check_configuration() anonymization tests' => sub {

    plan tests => 5;

    subtest 'AnonymousPatron not set, nobody using privacy = never' => sub {

        plan tests => 1;

        $schema->storage->txn_begin;

        my $plugin = build_plugin();

        neutralize_existing_privacy_never();
        t::lib::Mocks::mock_preference( 'AnonymousPatron', q{} );

        is(
            error_count( $plugin, 'anonymous_patron_not_set' ),
            0, 'No error reported when anonymization is never triggered'
        );

        $schema->storage->txn_rollback;
    };

    subtest 'AnonymousPatron not set, some patron uses privacy = never' => sub {

        plan tests => 1;

        $schema->storage->txn_begin;

        my $plugin = build_plugin();

        $builder->build_object( { class => 'Koha::Patrons', value => { privacy => 2 } } );
        t::lib::Mocks::mock_preference( 'AnonymousPatron', q{} );

        is( error_count( $plugin, 'anonymous_patron_not_set' ), 1, 'Unset AnonymousPatron reported' );

        $schema->storage->txn_rollback;
    };

    subtest 'AnonymousPatron points at a patron that does not exist' => sub {

        plan tests => 2;

        $schema->storage->txn_begin;

        my $plugin = build_plugin();

        $builder->build_object( { class => 'Koha::Patrons', value => { privacy => 2 } } );

        my $deleted_patron = $builder->build_object( { class => 'Koha::Patrons' } );
        my $borrowernumber = $deleted_patron->borrowernumber;
        $deleted_patron->delete;

        t::lib::Mocks::mock_preference( 'AnonymousPatron', $borrowernumber );

        is( error_count( $plugin, 'anonymous_patron_not_found' ), 1, 'Dangling AnonymousPatron reported' );
        is( error_count( $plugin, 'anonymous_patron_not_set' ),   0, 'Not also reported as unset' );

        $schema->storage->txn_rollback;
    };

    subtest 'AnonymousPatron correctly set' => sub {

        plan tests => 2;

        $schema->storage->txn_begin;

        my $plugin = build_plugin();

        $builder->build_object( { class => 'Koha::Patrons', value => { privacy => 2 } } );

        my $anonymous_patron = $builder->build_object( { class => 'Koha::Patrons' } );
        t::lib::Mocks::mock_preference( 'AnonymousPatron', $anonymous_patron->borrowernumber );

        is( error_count( $plugin, 'anonymous_patron_not_set' ),   0, 'No unset error' );
        is( error_count( $plugin, 'anonymous_patron_not_found' ), 0, 'No dangling error' );

        $schema->storage->txn_rollback;
    };

    subtest 'partners_category defaulting to privacy = never' => sub {

        plan tests => 2;

        $schema->storage->txn_begin;

        my $category = $builder->build_object(
            {
                class => 'Koha::Patron::Categories',
                value => { default_privacy => 'never' }
            }
        );

        my $plugin = build_plugin( { category => $category } );

        # No patron has privacy = never, but every partner patron created for this
        # central server will, so the AnonymousPatron setup still matters
        neutralize_existing_privacy_never();
        t::lib::Mocks::mock_preference( 'AnonymousPatron', q{} );

        is( error_count( $plugin, 'partners_category_privacy_never' ), 1, 'Partner category reported' );
        is( error_count( $plugin, 'anonymous_patron_not_set' ), 1, 'Unset AnonymousPatron reported because of it' );

        $schema->storage->txn_rollback;
    };
};

subtest 'default_notforloan tests' => sub {

    plan tests => 16;

    $schema->storage->txn_begin;

    my $central_server = 'd2ir';

    foreach my $case (
        [ 'unset',      undef,       -1, 0 ],
        [ 'empty',      q{},         -1, 0 ],
        [ 'old sample', '-1 | null', -1, 1 ],
        [ 'text',       'none',      -1, 1 ],
        [ '-1',         '-1',        -1, 0 ],
        [ '0',          '0',          0, 0 ],
        [ '2',          '2',          2, 0 ],
        )
    {
        my ( $label, $raw, $expected, $errors ) = @{$case};

        my $plugin = t::lib::Mocks::INNReach->new(
            {
                library  => $builder->build_object( { class => 'Koha::Libraries' } ),
                category => $builder->build_object( { class => 'Koha::Patron::Categories' } ),
                itemtype => $builder->build_object( { class => 'Koha::ItemTypes' } ),
                config   => { $central_server => { default_notforloan => 'PLACEHOLDER' } },
            }
        );

        # Written into the YAML as is, so it is read like a stored configuration
        my $yaml = $plugin->retrieve_data('configuration');
        if ( defined $raw ) {
            $yaml =~ s/^(\s*default_notforloan:).*$/$1 $raw/m;
        } else {
            $yaml =~ s/^\s*default_notforloan:.*\n//m;
        }
        $plugin->store_data( { configuration => $yaml } );

        is( $plugin->configuration->{$central_server}->{default_notforloan}, $expected, "$label: $expected is used" );

        my @found = grep { $_->{code} eq 'invalid_default_notforloan' } @{ $plugin->check_configuration };
        is( scalar @found,      $errors, "$label: " . ( $errors ? 'reported' : 'not reported' ) );
        is( $found[0]->{value}, $raw,    "$label: the stored value is reported" ) if $errors;
    }

    $schema->storage->txn_rollback;
};

subtest 'library_to_location code length tests' => sub {

    plan tests => 11;

    $schema->storage->txn_begin;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $plugin  = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $builder->build_object( { class => 'Koha::Patron::Categories' } ),
            itemtype => $builder->build_object( { class => 'Koha::ItemTypes' } ),
        }
    );

    # The mock maps the library to 'test1'
    my $stored = $plugin->retrieve_data('configuration');
    ( my $too_long = $stored ) =~ s/location: test1/location: test12/;
    ( my $five     = $stored ) =~ s/location: test1/location: abcde/;

    is( error_count( $plugin, 'library_location_too_long' ), 0, '5 characters are accepted' );

    # Saving from either editor goes through configure()
    my %template_params;
    my $template = Test::MockObject->new;
    $template->mock( 'param',  sub { my ( $self, %p ) = @_; %template_params = ( %template_params, %p ) } );
    $template->mock( 'output', sub { q{} } );
    my $plugin_module = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_module->mock( 'get_template', sub { $template } );
    $plugin_module->mock( 'output_html',  sub { } );

    my $save = sub {
        my ($yaml) = @_;
        %template_params = ();
        $plugin->{cgi} = CGI->new( { op => 'cud-save', view => 'yaml', configuration => $yaml } );
        $plugin->configure;
        return [ grep { $_->{code} =~ /^(configuration_not_saved|library_location_too_long)$/ }
                @{ $template_params{errors} } ];
    };

    my $errors = $save->($too_long);
    is( $plugin->retrieve_data('configuration'), $stored,   'A location code over 5 characters is not saved' );
    is( $template_params{configuration},         $too_long, 'The refused configuration is shown again' );
    is( $errors->[0]->{code},                    'configuration_not_saved',   'Reported as not saved, first' );
    is( $errors->[1]->{code},                    'library_location_too_long', 'The code is reported' );
    is( $errors->[1]->{value},                   'test12',                    'With its value' );
    is( $errors->[1]->{library},                 $library->branchcode,        'And its library' );

    $errors = $save->($five);
    is( $plugin->retrieve_data('configuration'), $five, 'A 5-character code is saved' );
    is( scalar @{$errors},                       0,     'Nothing reported' );

    # A configuration stored before the limit is reported on the configuration page
    $plugin->store_data( { configuration => $too_long } );
    is( error_count( $plugin, 'library_location_too_long' ), 1, 'A stored code over 5 characters is reported' );

    # Unparseable YAML is still saved, so it can be fixed from the YAML editor
    $save->("not: [valid");
    is( $plugin->retrieve_data('configuration'), "not: [valid", 'Unparseable YAML is still saved' );

    $schema->storage->txn_rollback;
};

=head2 Helper methods

=head3 build_plugin

    my $plugin = build_plugin( [ { category => $category } ] );

Returns a configured plugin instance.

=cut

sub build_plugin {
    my ($params) = @_;

    $params //= {};

    return t::lib::Mocks::INNReach->new(
        {
            library  => $builder->build_object( { class => 'Koha::Libraries' } ),
            category => $params->{category} // $builder->build_object( { class => 'Koha::Patron::Categories' } ),
            itemtype => $builder->build_object( { class => 'Koha::ItemTypes' } ),
        }
    );
}

=head3 neutralize_existing_privacy_never

    neutralize_existing_privacy_never();

Clears any pre-existing privacy = 'never' patron from the test database, so
subtests can assert on the "nobody is using it" case. Goes straight to the
resultset to avoid running Koha::Patron->store on the whole table.

=cut

sub neutralize_existing_privacy_never {
    return $schema->resultset('Borrower')->search( { privacy => 2 } )->update( { privacy => 1 } );
}

=head3 error_count

    my $count = error_count( $plugin, $code );

Returns how many times I<$code> shows up in the configuration check results.

=cut

sub error_count {
    my ( $plugin, $code ) = @_;

    return scalar grep { $_->{code} eq $code } @{ $plugin->check_configuration };
}
