[% USE Koha %]

[% SET report = job.decoded_data %]
[% BLOCK report %]
    [% IF job.status == 'finished' %]
        [% IF report %]
            <div class="dialog message">
                The item has been notified as sent back correctly.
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
                [% CASE 'request_failed' %]
                    <span>Error sending <b>[% m.method | html %]</b> request: [% m.response | html %]</span>
                    [% IF m.method == 'item_in_transit' && report.ill_request_id %]
                        <form method="post" action="/cgi-bin/koha/ill/ill-requests.pl" style="margin-top: 1em;">
                            [% INCLUDE 'csrf-token.inc' %]
                            <input type="hidden" name="op" value="cud-force_item_in_transit" />
                            <input type="hidden" name="illrequest_id" value="[% report.ill_request_id | html %]" />
                            <label>
                                <input type="checkbox" name="confirm" value="1" required="required" />
                                Mark as in transit without notifying the central server
                            </label>
                            <button type="submit" class="btn btn-warning btn-sm" style="margin-left: 0.5em;">
                                <i class="fa fa-check"></i> Force mark as in transit
                            </button>
                        </form>
                    [% END %]
            [% CASE %]
                    <span>Unhandled error: [% m.error | html %]</span>
            [% END %]
        </div>
    [% END %]
[% END %]


[% BLOCK js %]
[% END %]
