[% IF whole.error %]
<p><a href="/cgi-bin/koha/ill/ill-requests.pl?op=illview&amp;illrequest_id=[% request.illrequest_id | uri %]">Return to the ILL request</a></p>
[% ELSIF whole.stage == "form" %]
<h2>Mark returned</h2>
<p>Use this when the item came back without the borrowing library receiving it (for example, returned to sender).</p>
<p>The request is closed in Koha (<em>Item checked in</em>) and the item is checked in, so it becomes available. <strong>The central server is not notified</strong>: resolve the request there too.</p>
[% base_url = "/cgi-bin/koha/ill/ill-requests.pl" %]
<form id="innreach_mark_returned_form" method="post" action="[% base_url | url %]">
    [% INCLUDE 'csrf-token.inc' %]
    <input type="hidden" name="op" value="cud-mark_returned" />
    <input type="hidden" name="method" value="mark_returned" />
    <input type="hidden" name="stage" value="confirm" />
    <input type="hidden" name="backend" value="INNReach" />
    <input type="hidden" name="illrequest_id" value="[% request.illrequest_id | html %]" />
    <fieldset class="rows">
        <ol>
            <li>
                <label for="mark_returned_confirm">Confirm:</label>
                <input type="checkbox" name="confirm" id="mark_returned_confirm" value="1" required="required" />
                <span>The item is back at this library</span>
            </li>
        </ol>
    </fieldset>
    <fieldset class="action">
        <input type="submit" class="btn btn-primary" value="Mark returned" />
        <a class="cancel" href="[% base_url | url %]?op=illview&amp;illrequest_id=[% request.illrequest_id | uri %]">Cancel</a>
    </fieldset>
</form>
[% END %]
