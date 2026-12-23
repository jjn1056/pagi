# Streaming Response Example
#
# Demonstrates chunked transfer encoding with trailers.
# Test with: curl -N http://localhost:5000/
#
# Note: Safari buffers chunked responses until complete (WebKit limitation).
# Use SSE or WebSockets for cross-browser progressive rendering.

use v5.40;
use Future::AsyncAwait;
use Future::IO;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';
    my $conn = $scope->{'pagi.connection'};
    $conn->on_disconnect(sub ($reason, $detail) {
        warn "Client left early: $reason\n";
    });

    # Start the response with chunked encoding and trailers
    await $send->({
        type     => 'http.response.start',
        status   => 200,
        headers  => [ [ 'content-type', 'text/plain' ] ],
        trailers => 1,
    });

    my $chunks = 3;
    for my $n (1 .. $chunks) {
        my $more = $n < $chunks ? 1 : 0;
        await $send->({
            type => 'http.response.body',
            body => "Chunk $n\n",
            more => $more,
        });

        # This sleep is deliberately unguarded. If the client leaves, it
        # still runs. A second is cheap here. Your app might check
        # $conn->is_connected before generating an expensive chunk, but
        # still finish a required audit write.
        await Future::IO->sleep(1) if $more;
    }

    await $send->({
        type    => 'http.response.trailers',
        headers => [ [ 'x-stream-complete', '1' ] ],
    });
}

\&app;
