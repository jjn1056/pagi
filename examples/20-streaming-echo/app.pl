use v5.40;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';
    my $conn = $scope->{'pagi.connection'};

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    my ($total, $count, $buffer) = (0, 0, '');

    my $end = $conn->end_future;
    my ($input, $tick);
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        $selector->add(data => 'end', f => $end);
        my %ready;
        my $n = 0;

        while ($conn->is_connected) {
            unless ($input) {
                $input = $receive->();
                # Let the loop or cleanup collect the receive's result exactly once.
                my $signal = $input->new;
                $input->on_ready(sub { $signal->done });
                $selector->add(data => 'input', f => $signal);
            }
            $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1)) unless $tick;

            # Handle one event per turn, input first when both are ready.
            %ready = await $selector->select unless %ready;
            last unless $conn->is_connected;

            if (delete $ready{input}) {
                my $received = $input;
                undef $input;
                my $event = $received->get;
                die "Incomplete HTTP body\n" unless $event->{type} eq 'http.request';
                $buffer .= $event->{body} // '';
                while ($buffer =~ s/\A\s*(-?\d+)\s*\n//) {
                    my $number = $1;
                    $total += $number;
                    ++$count;
                    await $send->({ type => 'http.response.body', body => "got $number, total $total\n", more => 1 });
                    return 0 unless $conn->is_connected;
                }
                return 1 unless $event->{more};
            }
            elsif (delete $ready{tick}) {
                undef $tick;
                ++$n;
                await $send->({ type => 'http.response.body', body => "tick $n: $count numbers so far\n", more => 1 });
            }
        }
        return 0;
    })->();

    # Only cancelling the handler cancels a receive still in middleware.
    $loop->on_cancel(sub { $input->cancel if $input });
    $loop->on_ready(sub {
        $end->cancel;
        $tick->cancel if $tick;
    });

    my $eof;
    try {
        $eof = await $loop;
    } catch ($error) {
        if ($input) {
            # A send and a read can fail together. Keep an independent
            # middleware failure visible even when the peer has left.
            $conn->abort('output failed') if $conn->is_connected && !$input->is_ready;
            try { await $input }
            catch ($read_error) {
                die $read_error if $error isa Future::Exception
                    && $error->category eq 'pagi.disconnected';
                warn $read_error unless $read_error isa Future::Exception
                    && $read_error->category eq 'pagi.disconnected';
            }
        }
        die $error;
    }
    await $input if $input;
    await $send->({ type => 'http.response.body', body => "done: $count numbers, total $total\n", more => 0 }) if $eof;
}

\&app;
