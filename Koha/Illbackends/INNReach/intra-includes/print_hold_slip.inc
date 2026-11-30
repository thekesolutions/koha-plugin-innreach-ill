[% USE raw %]
<h1>Hold slip</h1>
[% IF whole.value.has_hold %]
    <div class="btn-toolbar" style="margin-bottom: 1em;">
        <button type="button" id="innreach_print_hold_slip" class="btn btn-primary"><i class="fa fa-print"></i> Print</button>
        <a class="btn btn-default" href="/cgi-bin/koha/ill/ill-requests.pl?op=illview&amp;illrequest_id=[% request.illrequest_id | uri %]">Back to the request</a>
    </div>
    [%# The slip page opens the print dialog when it loads %]
    <iframe id="innreach_hold_slip" title="Hold slip" src="[% whole.value.slip_url | url %]" style="width: 100%; height: 600px; border: 1px solid #ccc;"></iframe>
    <script nonce="[% Koha.CSPNonce | $raw %]">
        document.getElementById('innreach_print_hold_slip').addEventListener('click', function () {
            document.getElementById('innreach_hold_slip').contentWindow.print();
        });
    </script>
[% ELSE %]
    <div class="alert alert-warning">This ILL request has no hold linked, so there is no hold slip to print.</div>
    <p><a href="/cgi-bin/koha/ill/ill-requests.pl?op=illview&amp;illrequest_id=[% request.illrequest_id | uri %]">Back to the request</a></p>
[% END %]
