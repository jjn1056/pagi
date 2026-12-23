use v5.40;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Ready qw(select_ready);

# Deliver typed ticks through $receive so layers inside this middleware
# can handle them like protocol events. Example 14 subscribes in the app.
package EventHub {
    sub new ($class) { bless { count => 0 }, $class }
    sub next_tick ($self) { $self->{tick} //= Future->new }

    sub publish ($self) {
        my $number = ++$self->{count};
        # A reader can ask for another tick inside done.
        my $waiting = delete $self->{tick} or return;
        $waiting->done($number);
    }

    async sub run ($self) {
        while (1) {
            await Future::IO->sleep(2);
            $self->publish;
        }
    }
}

sub with_ticks ($inner) {
    my $hub;   # created on lifespan startup; one per worker, shared by all scopes

    return async sub ($scope, $receive, $send) {
        # The middleware handles lifespan for the inner app.
        if ($scope->{type} eq 'lifespan') {
            await $receive->();  # lifespan.startup
            $hub = EventHub->new;
            await $send->({ type => 'lifespan.startup.complete' });

            await Future->wait_any(
                $hub->run,
                $receive->(),  # lifespan.shutdown
            );

            await $send->({ type => 'lifespan.shutdown.complete' });
            return;
        }

        # Observe departures without touching the input queue. A failed
        # read or write still belongs to the application.
        my $conn = $scope->{'pagi.connection'};
        $conn->on_disconnect(sub ($reason, $detail) {
            warn "Tick stream interrupted: $reason\n";
        });

        my ($input, $tick, @ready);
        my $wrapped_receive = async sub {
            # A cancelled wait leaves both inputs for the next call.
            # If both are ready, deliver input first and save the tick.
            unless (@ready) {
                $input //= $receive->();
                $tick //= $hub->next_tick;
                @ready = await select_ready($input, $tick);
            }
            my $event = shift @ready;
            if ($event == $tick) {
                undef $tick;
                return { type => 'tick', count => $event->get };
            }
            undef $input;
            return $event->get;
        };
        my $app = Future->call($inner, $scope, $wrapped_receive, $send);
        # This outermost layer reads directly from the server. Only that
        # contract lets it discard an unused receive. If another layer
        # wraps receive, wait for it to finish (example 18).
        $app->on_ready(sub {
            $input->cancel if $input && !$input->is_ready;
        });
        return await $app;
    };
}

# The inner app only needs the event types.
my $app = async sub ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ ['content-type', 'application/x-ndjson'] ],
    });

    while (1) {
        my $event = await $receive->();
        # Another layer may have finished the response. Exit here or
        # the loop can keep reading the same end event without pausing.
        last if $event->{type} eq 'http.disconnect';
        next unless $event->{type} eq 'tick';

        await $send->({
            type => 'http.response.body',
            body => qq({"tick":$event->{count}}\n),
            more => 1,
        });
    }
};

with_ticks($app);
