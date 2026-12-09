[%#
    Configuration errors, the contribution job confirmation and the notices about
    items of newly mapped item types. Shared by the form and the YAML editors.
    Expects 'view' to be set to the editor that includes it ('gui' or 'yaml').
%]
[% IF errors %]
    [% FOREACH error IN errors %]
        <div class="dialog error">
            [% SWITCH error.code %]
            [% CASE 'configuration_not_parseable' %]<span>The stored configuration could not be read. Please fix it using the <a href="/cgi-bin/koha/plugins/run.pl?class=[% CLASS | uri %]&method=configure&view=yaml">YAML editor</a>.</span><pre>[% error.value | html %]</pre>
            [% CASE 'ILLModule_disabled' %]<span>The <strong>mandatory</strong> system preference <a href="/cgi-bin/koha/admin/preferences.pl?op=search&searchfield=ILLModule">ILLModule</a> is disabled.</span>
            [% CASE 'CirculateILL_enabled' %]<span>The system preference <strong>CirculateILL</strong> is enabled, but it is incompatible with this plugin.</span>
            [% CASE 'undefined_partners_library_id' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>partners_library_id</strong> '[% error.value | html %]' is not defined on the system. Please define it <a href="/cgi-bin/koha/admin/branches.pl?op=add_form">here</a></span>
            [% CASE 'undefined_partners_category' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>partners_category</strong> '[% error.value | html %]' is not defined on the system.</span>
            [% CASE 'library_missing_description' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>library_to_location</strong> mapping for '[% error.library | html %]' is missing the <strong>description</strong>.</span>
            [% CASE 'configuration_not_saved' %]<span><strong>The configuration was not saved.</strong> Your changes are shown below; fix the problems listed and save again.</span>
            [% CASE 'library_location_too_long' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>library_to_location</strong> location code '[% error.value | html %]' for '[% error.library | html %]' is longer than the 5 characters allowed.</span>
            [% CASE 'library_missing_location' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>library_to_location</strong> mapping for '[% error.library | html %]' is missing the <strong>location</strong> code.</span>
            [% CASE 'invalid_default_notforloan' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>default_notforloan</strong> '[% error.value | html %]' is not a whole number. Virtual ILL items are created with -1 (not for loan) instead.</span>
            [% CASE 'anonymous_patron_not_set' %]<span>Some patrons have their privacy set to <strong>never</strong>, but the <a href="/cgi-bin/koha/admin/preferences.pl?op=search&searchfield=AnonymousPatron">AnonymousPatron</a> system preference is not set. Koha cannot anonymize their checkouts and holds, and aborts the checkin or hold transition instead, which also discards any work this plugin did in the same transaction.</span>
            [% CASE 'anonymous_patron_not_found' %]<span>The <a href="/cgi-bin/koha/admin/preferences.pl?op=search&searchfield=AnonymousPatron">AnonymousPatron</a> system preference points at patron '[% error.value | html %]', which does not exist. Anonymizing checkouts and holds will fail, aborting the checkin or hold transition, which also discards any work this plugin did in the same transaction.</span>
            [% CASE 'contribute_invalid_central_server' %]<span>Cannot contribute items: '[% error.value | html %]' is not a configured central server.</span>
            [% CASE 'contribute_no_mapped_itypes' %]<span>[<strong>[% error.central_server | html %]</strong>] Cannot contribute items: none of the requested item types are mapped in <strong>local_to_central_itype</strong>.</span>
            [% CASE 'sync_agencies_invalid_central_server' %]<span>Cannot sync agencies: '[% error.value | html %]' is not a configured central server.</span>
            [% CASE 'sync_agencies_failed' %]<span>[<strong>[% error.central_server | html %]</strong>] The agencies could not be synced with the central server.</span><pre>[% error.value | html %]</pre>
            [% CASE 'partners_category_privacy_never' %]<span>[<strong>[% error.central_server | html %]</strong>] The configured <strong>partners_category</strong> '[% error.value | html %]' has its default privacy set to <strong>never</strong>. Every virtual ILL patron created for this central server will have its checkouts and holds anonymized, which is rarely what you want for partner libraries. Change it <a href="/cgi-bin/koha/admin/categories.pl">here</a>.</span>
            [% END %]
        </div>
    [% END %]
[% END %]

[% IF contribute_job_id %]
    <div class="dialog message">
        <span>Contribution of the newly mapped items has been queued. You can follow its progress on the <a href="/cgi-bin/koha/admin/background_jobs.pl?op=view&amp;id=[% contribute_job_id | uri %]">job details page</a>. Items are sent to the central server by the INN-Reach task queue daemon.</span>
    </div>
[% END %]

[% IF agencies_synced %]
    <div class="dialog message">
        <span>[<strong>[% agencies_synced.central_server | html %]</strong>] Agencies synced with the central server: [% agencies_synced.created | html %] new, [% agencies_synced.updated | html %] updated. They are listed on the central server's <strong>Agencies</strong> tab.</span>
    </div>
[% END %]

[% FOREACH pending IN pending_contributions %]
    <div class="dialog alert">
        <p>[<strong>[% pending.central_server | html %]</strong>] New item type mappings were added for <strong>[% pending.itypes.join(', ') | html %]</strong>. <strong>[% pending.count | html %]</strong> item(s) of these types match the contribution rules but haven't been contributed yet. Existing items are not contributed automatically.</p>
        <form method="post">
            <input type="hidden" name="class"          value="[% CLASS | html %]"/>
            <input type="hidden" name="method"         value="configure"/>
            <input type="hidden" name="view"           value="[% view | html %]"/>
            <input type="hidden" name="op"             value="cud-contribute_itypes"/>
            <input type="hidden" name="central_server" value="[% pending.central_server | html %]"/>
            [% FOREACH itype IN pending.itypes %]
                <input type="hidden" name="itype" value="[% itype | html %]"/>
            [% END %]
            [% INCLUDE 'csrf-token.inc' %]
            <button type="submit" class="btn btn-default">Contribute these items in the background</button>
        </form>
    </div>
[% END %]
