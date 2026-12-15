use strict;
use warnings;
use Future::AsyncAwait;
use Future::IO;

async sub app {
    my ($scope, $receive, $send) = @_;

    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'sse';
    my $conn = $scope->{'pagi.connection'};

    await $send->({
        type    => 'sse.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/event-stream' ] ],
    });

    my @events = (
        { event => 'tick', data => '1' },
        { event => 'tick', data => '2' },
        { event => 'done', data => 'finished' },
    );

    for my $msg (@events) {
        # The sleep stands in for an expensive lookup just for this subscriber.
        # If they disconnect, cancel the wait because no one needs the result.
        await $conn->cancel_on_end(sub { Future::IO->sleep(1) });
        return unless $conn->is_connected;
        await $send->({ type => 'sse.send', %$msg });
    }

    # A finite stream ends with sse.close, sent only to a client that is
    # still there: a stream cut short does not claim to be complete.
    await $send->({ type => 'sse.close' }) if $conn->is_connected;
}

\&app;  # Return coderef when loaded via do
