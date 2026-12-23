use v5.40;
use Future 0.51;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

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

        my $selector = Future::Selector->new;
        my ($input, $tick, $batch, %ready);

        # This example assumes a single reader with one call in flight.
        # Drain a whole batch before selecting again.
        my $wrapped_receive = async sub {
            unless (%ready) {
                $selector->add(data => 'input', f => $input = $receive->()) unless $input;
                # Give cleanup a private wait it can cancel without stopping the tick.
                unless ($tick) {
                    $tick = Future->wait_any(also => $hub->next_tick);
                    $selector->add(data => 'tick', f => $tick);
                }
                # If the reader cancels, keep the selection for its next call.
                $batch //= $selector->select;
                %ready = await Future->wait_any(also => $batch);
                undef $batch;
            }
            if (my $event = delete $ready{input}) {
                undef $input;
                return $event->get;
            }
            my $update = delete $ready{tick};
            undef $tick;
            return { type => 'tick', count => $update->get };
        };
        my $app = Future->call($inner, $scope, $wrapped_receive, $send);
        # This outermost layer reads directly from the server. Only that
        # contract lets it discard an unused receive. If another layer
        # wraps receive, wait for it to finish (example 18).
        $app->on_ready(sub {
            for my $wait ($input, $tick, $batch) {
                $wait->cancel if $wait && !$wait->is_ready;
            }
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
