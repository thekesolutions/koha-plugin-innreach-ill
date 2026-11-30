[% USE Koha %]

[% SET report = job.decoded_data.report %]
[% BLOCK report %]
    [% IF job.status == 'finished' %]
        [% IF report %]
            <div class="dialog message">
                [% report.queued | html %] item(s) of type(s) <strong>[% report.itypes.join(', ') | html %]</strong>
                were queued for contribution to <strong>[% report.central_server | html %]</strong>.
                The INN-Reach task queue daemon will send them to the central server.
            </div>
        [% ELSE %]
            <div class="dialog message">
               Job data could not be read, see the logs for details
            </div>
        [% END %]
    [% ELSIF job.status == 'cancelled' %]
        <span>The job has been cancelled before it finished.</span>
    [% END %]
[% END %]

[% BLOCK detail %]
    [% FOR m IN job.messages %]
        <div class="dialog message">
            [% IF m.type == 'success' %]
                <i class="fa fa-check success"></i>
            [% ELSIF m.type == 'warning' %]
                <i class="fa-solid fa-triangle-exclamation warn"></i>
            [% ELSIF m.type == 'error' %]
                <i class="fa fa-exclamation error"></i>
            [% END %]
            [% SWITCH m.code %]
                [% CASE 'items_queued' %]
                    <span>[% m.count | html %] item(s) queued for contribution to [% m.central_server | html %].</span>
                [% CASE %]
                    <span>Unhandled error: [% m.error | html %]</span>
            [% END %]
        </div>
    [% END %]
[% END %]


[% BLOCK js %]
[% END %]
