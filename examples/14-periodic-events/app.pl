use v5.40;
use Future 0.51;
use Future::AsyncAwait;
use Future::IO;
use JSON::PP qw(encode_json);

# One hub per worker. Each viewer owns just its wait for the next tick.
package TickHub {
    sub new ($class) { bless { count => 0, beats => 0 }, $class }

    sub count ($self)     { $self->{count} }
    sub beats ($self)     { $self->{beats} }
    sub beat ($self)      { ++$self->{beats} }
    sub next_tick ($self) { $self->{tick} //= Future->new }

    sub publish ($self) {
        my $number = ++$self->{count};
        # A reader can ask for another tick inside done.
        my $waiting = delete $self->{tick} or return;
        $waiting->done($number);
    }
}

async sub every ($seconds, $action) {
    while (1) {
        await Future::IO->sleep($seconds);
        $action->();
    }
}

async sub handle_lifespan ($scope, $receive, $send) {
    await $receive->();  # lifespan.startup
    my $hub = $scope->{state}{ticks} = TickHub->new;
    await $send->({ type => 'lifespan.startup.complete' });

    # Shutdown stops both loops. A timer failure stops its sibling and propagates.
    await Future->wait_any(
        every(2, sub { $hub->publish }),
        every(5, sub { $hub->beat }),
        $receive->(),  # lifespan.shutdown
    );
    await $send->({ type => 'lifespan.shutdown.complete' });
}

async sub send_json ($send, $data) {
    await $send->({
        type => 'http.response.start', status => 200,
        headers => [['content-type', 'application/json']],
    });
    await $send->({ type => 'http.response.body', body => encode_json($data), more => 0 });
}

async sub handle_http ($scope, $send) {
    my $hub = $scope->{state}{ticks};
    my $path = $scope->{path};
    my $stream = $path eq '/stream';

    unless ($stream || $path eq '/next') {
        return await send_json($send, {
            count => $hub->count, beats => $hub->beats,
            hint => 'GET /next to wait for the next tick',
        });
    }

    if ($stream) {
        await $send->({
            type => 'http.response.start', status => 200,
            headers => [['content-type', 'application/x-ndjson']],
        });
    }

    my $conn = $scope->{'pagi.connection'};
    while ($conn->is_connected) {
        # Only the tick is shared. Give each wait its own end observer.
        my $tick = await Future->wait_any(
            also => $hub->next_tick,
            $conn->end_future,
        );
        last unless $conn->is_connected;
        my $data = { tick => $tick };
        return await send_json($send, $data) unless $stream;
        await $send->({ type => 'http.response.body', body => encode_json($data) . "\n", more => 1 });
    }
}

async sub app ($scope, $receive, $send) {
    return await handle_lifespan($scope, $receive, $send) if $scope->{type} eq 'lifespan';
    return await handle_http($scope, $send) if $scope->{type} eq 'http';
    die "Unsupported scope type: $scope->{type}";
}

\&app;
