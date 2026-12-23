use v5.40;
use Future::AsyncAwait;
use Future::IO;

my ($next_id, $saved) = (0, 0);

async sub save_session ($id, $messages) {
    await Future::IO->sleep(0.2);  # Stand in for an asynchronous store.
    ++$saved;
    print STDERR "session $id: saved ", scalar(@$messages), " message(s)\n";
}

async sub app ($scope, $receive, $send) {
    if ($scope->{type} eq 'lifespan') {
        await $receive->();  # lifespan.startup
        await $send->({ type => 'lifespan.startup.complete' });

        await $receive->();  # lifespan.shutdown
        print STDERR "shutdown: $saved session(s) saved\n";
        return await $send->({ type => 'lifespan.shutdown.complete' });
    }

    die "Unsupported scope type: $scope->{type}" unless $scope->{type} eq 'websocket';
    return unless (await $receive->())->{type} eq 'websocket.connect';
    await $send->({ type => 'websocket.accept' });

    my $id = ++$next_id;
    my @messages;
    my $error;
    try {
        while (1) {
            my $event = await $receive->();
            if ($event->{type} eq 'websocket.disconnect') {
                # A peer can copy the Close text, but not the server's reason token.
                my $why = $scope->{'pagi.connection'}->disconnect_reason // 'client left';
                $why = 'client left' if $why eq 'client_closed';
                $why = 'server shutdown' if $why eq 'server_shutdown';
                print STDERR "session $id: ended ($why, code $event->{code})\n";
                last;
            }
            next unless $event->{type} eq 'websocket.receive';
            push @messages, $event->{text} // '';
            await $send->({ type => 'websocket.send', text => "noted: " . scalar(@messages) });
        }
    } catch ($e) {
        $error = $e;
    }

    # Save even if the acknowledgement failed. Keep both errors if the store fails too.
    await save_session($id, \@messages)->on_fail(sub { warn $error if defined $error });
    die $error if defined $error;
}

\&app;
