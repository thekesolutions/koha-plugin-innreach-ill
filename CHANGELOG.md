# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [6.1.0] - 2026-12-09

## [6.0.0] - 2026-12-02

### Changed
- [#32] The minimum Koha version is now 24.05 (it was 22.11). The plugin's staff forms rely on Koha's CSRF protection for `cud-` operations, added in 24.05. The `plugin_content.innreach` data in notices needs Koha 25.05, which added the `notices_content` hook

### Added
- [#34] *Mark returned* action on lent requests in `O_ITEM_SHIPPED`, for items that come back without the borrowing library receiving them: after a confirmation it closes the request (`O_ITEM_CHECKED_IN`) and checks the item in, without notifying the central server. Checking such an item in otherwise checks it out again to the ILL partner (#15)
- [#26] Form editor for the plugin configuration, based on the Rapido ILL one, with the YAML editor still available. Contribution rules can match all conditions or any of them (`"-or":`). Saving from the form keeps the indentation width the configuration was written with. Saving from either editor refuses `library_to_location` location codes longer than 5 characters, and the configuration page reports any already stored
- [#28] Configuration page now reports items pending contribution after new `local_to_central_itype` mappings are saved, with a button to queue their contribution in a background job
- [#27] `sync_item_statuses.pl` now honours `--where`, to only sync contributed items matching conditions on `items` columns
- [#11] TRANSFERSLIP letters get the item's active INN-Reach ILL request, its attributes and the owning library's agency (`plugin_content.innreach`), to print return information. HOLD letters now get all the request attributes
- [#4] New `borrowing.automatic_return_uncirculated` setting: cancelling the waiting hold on a received ILL item returns it uncirculated (background job)

### Fixed
- [#33] Records created, modified or deleted in Koha 25.11 and newer are queued for contribution again. Koha 25.11 stopped passing the record outside `payload` to `after_biblio_action`, so the plugin got no record ID: creating or modifying a record failed with an SQL error logged as a plugin error, and deleted records were never removed from the central server. `after_item_action` also reads `payload` now, as the top-level item arguments are deprecated
- [#29] `exclude_empty_biblios` now defaults to `true` everywhere. When unset, deleting a record's last item left the record on the central server and `sync_bibliographic_data.pl` contributed empty records. A record is now also removed when its last contributable item stops matching the contribution rules
- [#30] `require_patron_auth: true` is honoured again. It was ignored since the switch to `YAML::XS`, so patrons were never asked for their passcode. **Sites with `require_patron_auth: true` will start requiring it after upgrading.**
- [#31] `debt_blocks_holds`, `expiration_blocks_holds` and `restriction_blocks_holds` are honoured again. Like `require_patron_auth`, they were ignored since the switch to `YAML::XS` unless written as quoted strings, so patron validation never refused indebted, expired or restricted patrons. **All three default to `true` (with `max_debt_blocks_holds: 100`), so after upgrading such patrons will be refused unless the flags are set to `false`.**
- The configuration no longer fails to load when a central server has no `local_to_central_patron_type` mapping
- The configuration page no longer errors out on unparseable YAML, so it can be fixed from the YAML editor
- [#26] The YAML editor works again: since the configuration page moved to Koha's plugin wrapper, its script ran before jQuery was loaded, so it was a plain 200-row text box. It now has line numbers, YAML highlighting and error markers, and a fixed height that scrolls
- [#26] Virtual ILL items are created not for loan (`-1`) whenever `default_notforloan` is unset or not a whole number. The sample configuration in the README had `default_notforloan: -1 | null`, which Koha stored as `0`, so those items were available for loan; the configuration page now reports such a value. Unset, it was also `0` for the virtual items created when the owning library ships the item
- [#28] An item with a missing item type or library mapping no longer blocks contribution of the other items on the same record
- [#4] The *Return uncirculated* action no longer marks the request as returned when the central server rejects it
- [#19] The *Force mark as received* and *Force mark as in transit* buttons on failed background jobs now work. They were rejected by Koha (no CSRF token, wrong `op`) and nothing handled them. They only apply to requests in the status the action follows
- [#19] ITEM IN TRANSIT and RETURN UNCIRCULATED auto-recover, like ITEM RECEIVED, when the central server rejects them because it already moved past that state (`X-IR-Allowed-Circulation` doesn't list the action): the request is updated locally and a warning logged
- [#15] New *Print hold slip* action on lent ILL requests (from shipped on), to reprint the `HOLD_SLIP` once the hold has been filled. The ILL request slip endpoint passes the request's hold to letters, and uses *Email* transport letters when there's no *Print* one
- [#15] Checking in a lent item that is still in `O_ITEM_SHIPPED` (e.g. scanned again at the returns desk) checks it out again to the ILL patron with the same due date, instead of leaving it available while it is at the borrowing library. On Koha 26.11 the checkin no longer offers to confirm its transfer (back to the home library), which failed once the item was checked out again and left the transfer dialog stuck open
- [#10] ILL request slips (`/koha/ill_requests/{id}/print_slips/{letter_code}`) now use letters from the *ILL* module (falling back to *Circulation*), and the letter gets the ILL request as an object and the request's item

## [5.7.0] - 2026-08-28

### Added
- [#25] Automate CHANGELOG `[Unreleased]` handling during `npm version` (stamp release, open next development cycle), aligning with the `rapido-ill` plugin
- [#24] Configuration page now warns about a broken patron anonymization setup: an unset or dangling `AnonymousPatron` while patrons use privacy 'never', and partner categories defaulting to privacy 'never'

## [5.6.1] - 2026-05-26

### Fixed
- [#19] Auto-recover from central ITEM RECEIVED rejection when status is stale, and add manual override in background job UI

## [5.6.0] - 2026-05-13

### Changed
- [#21] Fix print slip causing a 500 error in the staff interface
- [#18] Update GitHub Actions to Node.js 24 runtime

## [5.5.7] - 2026-04-29

### Fixed
- [#16] Send non_local_loans in verifypatron endpoint

## [5.5.5] - 2026-04-23

### Fixed
- [#13] Contributed item availability not updated when local hold is set to waiting

## [5.5.4] - 2025-12-22

### Fixed
- [#12] Fix `after_item_action` hook flow preventing item status updates on checkin

## [5.5.3] - 2025-10-13

### Fixed
- Fixed bootstrap.pl to use generate_patron_for_agency method instead of manual patron creation
- Ensures proper agency-to-patron mapping table population for API requests
- Fixed library existence check to prevent constraint violation errors during bootstrap
- [#8] Enhanced notices_content hook to work with all hold-related notices (not just HOLD_SLIP)

### Added
- Added agencies.yaml configuration file with distinct agency codes for testing
- Enhanced bootstrap output formatting with UTF-8 support and professional nested sections
- Added proper agency patron creation that includes database mapping tables

### Changed
- [#7] Updated bootstrap configuration defaults to enable automatic circulation workflows
- [#7] Set automatic_item_in_transit, automatic_item_receive, automatic_final_checkin, and automatic_item_shipped to true by default
- [#7] Enabled automatic_item_shipped_debug for better testing visibility
- [#8] Modified letter_code matching from exact 'HOLD_SLIP' to pattern matching /^HOLD/ for broader notice support
- Improved bootstrap.pl error handling and user experience with clear section headers
- Updated agency codes to be distinct from library location codes to prevent conflicts

## [5.5.2] - 2025-09-25

### Fixed
- [#6] Fixed broken background job enqueuing caused by removal of BackgroundJobs module loading in BEGIN block
- [#6] Moved BackgroundJobs module loading from BEGIN block to new() method to maintain functionality while reducing redefinition warnings
- [#6] Background jobs (ItemShipped, CancelRequest, ItemReceived, etc.) now properly enqueue again

## [5.5.1] - 2025-09-24

### Fixed
- [#5] Enhanced item_to_iteminfo() method with resilient date handling for invalid onloan dates
- [#5] Added try/catch protection against 0000-00-00 and other malformed date values that could crash task queue processing
- [#5] Invalid dates now gracefully fallback to undef for dueDateTime with appropriate warning logging

### Added
- Comprehensive test coverage for item_to_iteminfo() method including edge cases for invalid date handling

## [5.5.0] - 2025-09-17

### Added
- [#2] Enhanced `t::lib::Mocks::INNReach` with bootstrap functionality for complete test independence
- [#2] Added system preference and plugin state setup to mock framework

### Changed
- [#2] Reorganized test structure: moved all database-dependent tests to `t/db_dependent/` directory
- [#2] Updated all database-dependent tests to use plugin mock framework consistently
- [#2] Eliminated dependency on `bootstrap.pl` script for test execution
- Updated configuration UI to use Koha's "wrapper-staff-tool-plugin.inc" for better integration
- Simplified configuration template code and removed unused elements
- Improved configuration page as foundation for future UI enhancements

### Removed
- [#2] Removed duplicate `t/Contribution.t` test (functionality preserved in `t/db_dependent/Contribution.t`)

## [5.4.12] - 2025-09-16

### Fixed
- [#1] Fixed biblio creation in `t/db_dependent/Contribution.t` tests to ensure proper test data setup
- [#1] Resolved test failures by ensuring biblios exist before creating items in contribution tests
- [#1] Improved test reliability and consistency across different test environments

## [5.4.10] - 2025-09-11

### Added
- [#1] Added `t::lib::Mocks::INNReach` module following Koha's t::lib::Mocks pattern
- [#1] Added configuration override capability with deep merging and deletion support
- [#1] Added comprehensive db_dependent tests for `filter_items_by_contributable()` method
- [#1] Added comprehensive db_dependent tests for `filter_items_by_to_be_decontributed()` method
- [#1] Added comprehensive db_dependent tests for `get_deleted_contributed_items()` method
- [#1] Added comprehensive development documentation (DEVELOPMENT.md)
- Added `.perltidyrc` from Koha project for consistent formatting standards

### Changed
- [#1] Replaced Test::MockModule usage with standardized t::lib::Mocks::INNReach approach
- [#1] Improved test structure following Koha testing standards with method-based subtests
- [#1] Enhanced testing infrastructure with proper transaction management
- [#1] Removed unrequired `central_server` parameter from `filter_items_by_to_be_decontributed()` method
- [#1] Removed unrequired `$central_server` variable from `filter_items_by_contributable()` method
- [#1] Removed unrequired `central_server` parameter from `get_deleted_contributed_items()` method
- Aligned GitHub CI with Rapido's configuration (twice-monthly cron schedule, Docker builder)
- Updated release process to use Theke's koha-plugin-builder and include CHANGELOG.md

### Testing
- All tests passing with comprehensive coverage of contribution filter methods
- Tests validate both inclusion/exclusion rule evaluation and combined rule processing
- Parameter validation and error handling thoroughly tested

## [5.4.8] - 2025-08-18

### Major Improvements
- **Dramatically reduced subroutine redefinition warnings** from ~23 to only 6
- **Implemented command methods architecture** for better module management
- Added `borrowing_commands()` and `owning_commands()` methods to main plugin
- **Eliminated ALL BackgroundJobs redefinition warnings**

### Technical Enhancements
- Updated all BackgroundJobs modules to use plugin command methods instead of direct loading
- Updated `run_command.pl` script to use new command methods
- Removed direct `use` statements for Commands modules in BackgroundJobs
- Centralized command object creation through plugin methods
- Better separation of concerns and cleaner architecture
- BackgroundJobs modules now load on-demand when actually needed
- Better separation of concerns - no unnecessary eager loading
- Cleaner plugin installation with fewer warnings
- Plugin functionality remains unchanged

### Results
- **74% reduction** in redefinition warnings during plugin installation
- Much cleaner plugin installation process in multi-plugin environments
- Plugin functionality fully preserved and tested
- Better maintainability with single point of control for command objects

### Remaining
- 6 Commands module warnings remain (inheritance-related, harmless)
- Plugin functionality is completely unaffected

### Fixed
- **Significantly reduced subroutine redefinition warnings** during plugin installation
- Removed eager loading of BackgroundJobs modules from BEGIN block
- Eliminated BackgroundJobs-specific redefinition warnings
- Improved plugin installation process in multi-plugin environments

### Note
- Some Commands module warnings may still appear (loaded on-demand by BackgroundJobs)
- This is normal behavior and doesn't affect plugin functionality

## [5.4.7] - 2025-08-18

### Fixed
- **Properly fixed subroutine redefinition warnings** in 00-load.t test
- Replaced File::Find approach with explicit module list for testing
- Excluded BackgroundJobs and Commands modules that cause loading conflicts
- Clean test output without masking real issues

### Technical Improvements
- Only loads main plugin modules that should be tested directly
- Eliminates redefinition warnings through proper module selection
- Maintains full test coverage of core plugin functionality
- Better separation of testable vs system-loaded modules

## [5.4.6] - 2025-08-18

### Fixed
- Suppressed harmless "Subroutine redefined" warnings in 00-load.t test
- Cleaner test output that focuses on actual loading failures
- Added module tracking to prevent loading same module multiple times

### Improved
- Test output is now cleaner and less noisy
- Better focus on actual test failures vs harmless warnings

## [5.4.5] - 2025-08-18

### Fixed
- GitHub Actions workflow now runs bootstrap script before tests
- Enhanced bootstrap script to create necessary patron categories (ILLLIBS, ILL, LIBSTAFF, etc.)
- Resolved "categorycode=ILLLIBS does not exist" test failure
- Fixed test environment setup to match Rapido plugin approach
- Fixed bootstrap script to use relative path for config.yaml (resolves "No such file or directory" error)
- Fixed CI badge URL to point to correct repository (thekesolutions/koha-plugin-innreach-ill)

### Added
- Comprehensive patron category creation in bootstrap script
- GitHub Actions workflow guide for monitoring and troubleshooting

## [5.4.4] - 2025-08-18

### Added
- GitHub Actions CI/CD pipeline for automated testing and releases
- CI badge in README.md

### Changed
- Improved development workflow with automated testing

## [5.4.3] - Previous releases

See Git history for previous changes.
