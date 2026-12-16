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
    $conn->on_disconnect(sub {
        warn "Client left early: $_[0]\n";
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
        return unless $conn->is_connected;

        my $more = $n < $chunks ? 1 : 0;
        await $send->({
            type => 'http.response.body',
            body => "Chunk $n\n",
            more => $more,
        });

        return unless $conn->is_connected;
        await Future::IO->sleep(1) if $more;
    }

    await $send->({
        type    => 'http.response.trailers',
        headers => [ [ 'x-stream-complete', '1' ] ],
    });
}

\&app;
