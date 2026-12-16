use strict;
use warnings;
use Future::AsyncAwait;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    my $body = '';
    while (1) {
        my $event = await $receive->();
        return if $event->{type} eq 'http.disconnect';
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
