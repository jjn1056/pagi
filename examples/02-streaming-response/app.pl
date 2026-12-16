# Streaming Response Example
#
# Demonstrates chunked transfer encoding with trailers.
# Test with: curl -N http://localhost:5000/
#
# Note: Safari buffers chunked responses until complete (WebKit limitation).
# Use SSE or WebSockets for cross-browser progressive rendering.

use strict;
use warnings;
use Future::AsyncAwait;
use Future::IO;

async sub app {
    my ($scope, $receive, $send) = @_;

    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';
    my $conn = $scope->{'pagi.connection'};
    return unless $conn->is_connected;

    # Start the response with chunked encoding and trailers
    await $send->({
        type     => 'http.response.start',
        status   => 200,
        headers  => [ [ 'content-type', 'text/plain' ] ],
        trailers => 1,
    });

    my $chunks = 3;
    for my $n (1 .. $chunks) {
        last unless $conn->is_connected;

        await $send->({
            type => 'http.response.body',
            body => "Chunk $n\n",
            more => 1,
        });

        await Future::IO->sleep(1) if $n < $chunks && $conn->is_connected;
    }

    # The end of the response, and its trailer, say the body is complete, so
    # they go only to a client that is still there.
    unless ($conn->is_connected) {
        warn "Client left early: " . ($conn->disconnect_reason // 'unknown') . "\n";
        return;
    }
    await $send->({ type => 'http.response.body', body => '', more => 0 });
    return unless $conn->is_connected;
    await $send->({
        type    => 'http.response.trailers',
        headers => [ [ 'x-stream-complete', '1' ] ],
    });
}

\&app;
