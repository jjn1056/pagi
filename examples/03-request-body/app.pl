use v5.40;
use Future::AsyncAwait;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    my $body = '';
    while (1) {
        my $event = await $receive->();
        die "Incomplete HTTP body\n" unless $event->{type} eq 'http.request';
        $body .= $event->{body} // '';
        last unless $event->{more};
    }

    my $message = length $body ? "You sent: $body" : "No body provided";

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    await $send->({ type => 'http.response.body', body => $message, more => 0 });
}

\&app;
