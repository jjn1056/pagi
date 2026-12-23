use v5.40;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    return unless (await $receive->())->{type} eq 'websocket.connect';
    await $send->({ type => 'websocket.accept' });

    my ($input, $tick);
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        $selector->add(data => 'input', f => $input = $receive->());
        $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));

        my $n = 0;
        while (1) {
            my %ready = await $selector->select;
            if ($ready{input}) {
                my $frame = $input->get;
                return if $frame->{type} eq 'websocket.disconnect';
                my $text = $frame->{text};
                if (defined $text) {
                    return await $send->({ type => 'websocket.close', code => 1000 }) if $text eq 'bye';
                    await $send->({ type => 'websocket.send', text => "you said: \U$text" });
                }
                $selector->add(data => 'input', f => $input = $receive->());
            }
            if ($ready{tick}) {
                ++$n;
                await $send->({ type => 'websocket.send', text => "server tick #$n" });
                $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));
            }
        }
    })->();

    # We own the bare server read. For receive middleware see wrapped-receive.pl.
    $loop->on_ready(sub {
        $tick->cancel if $tick;
        $input->cancel if $input;
    });
    await $loop;
}

\&app;
