use strict;
use warnings;
use Test2::V0;
use FindBin;
use Future;

plan skip_all => 'POD examples use Perl 5.40' if $] < 5.040;

# Run the published snippets with explicit suspension points. No socket or
# installed PAGI server participates in these tests.
sub load_sub {
    my ($path, $name) = @_;
    open my $fh, '<', "$FindBin::Bin/../lib/PAGI/$path.pod" or die "$path: $!";
    my $pod = do { local $/; <$fh> };
    my ($code) = $pod =~ /^(    async sub \Q$name\E .*?^    \})$/ms or die "Missing $name in $path";
    eval "use v5.40; use Future::AsyncAwait; $code";
    die $@ if $@;
}

load_sub('Spec/Www', 'read_sse_body');
load_sub('Spec/Www', 'post_sse');
load_sub('Spec/Www', 'stream_events');
load_sub('Cookbook', 'import_upload');
load_sub('Upgrading', 'read_upload');
load_sub('Upgrading', 'send_lines');

my @gone = ("lost peer\n", 'pagi.disconnected', 'client_closed', 'extra detail');

subtest 'upgrade examples require complete input and await every write' => sub {
    my @input = (
        Future->done({type => 'http.request', body => '', more => 1}),
        Future->done({type => 'http.request', body => 'last'}),
    );
    is read_upload(sub { shift @input })->get, 'last';
    is [read_upload(sub { Future->fail(@gone) })->failure], \@gone;
    like dies { read_upload(sub { Future->done({type => 'http.disconnect'}) })->get }, qr/incomplete/i;

    my @events;
    my $write = Future->new;
    my $app = send_lines(sub { push @events, $_[0]; @events == 2 ? $write : Future->done }, qw(a b));
    is [map { $_->{type} } @events], [qw(http.response.start http.response.body)];
    ok !$app->is_ready;
    $write->fail(@gone);
    is [$app->failure], \@gone;
    is scalar @events, 2, 'no second line or synthetic ending';

    @events = ();
    send_lines(sub { push @events, $_[0]; Future->done }, qw(a b))->get;
    is [map { [$_->{body}, $_->{more}] } @events[1..$#events]], [["a\n", 1], ["b\n", 0]];
};

subtest 'an empty list still completes the HTTP body' => sub {
    my @sent;
    send_lines(sub { push @sent, $_[0]; Future->done })->get;
    is $sent[-1], {type => 'http.response.body', body => '', more => 0};
};

subtest 'POST SSE starts the stream only after receiving the entire body' => sub {
    for my $complete (0, 1) {
        my $last = Future->new;
        my @input = (Future->done({type => 'sse.request', body => 'a', more => 1}), $last);
        my @sent;
        my $app = post_sse({type => 'sse', method => 'POST'}, sub { shift @input },
                           sub { push @sent, $_[0]; Future->done });
        ok !$app->is_ready;
        is \@sent, [];
        if ($complete) {
            $last->done({type => 'sse.request', body => 'bc'});
            ok $app->is_done;
            is [map { $_->{type} } @sent], [qw(sse.start sse.send sse.close)];
            is $sent[1]{data}, '3';
        } else {
            $last->fail(@gone);
            is [$app->failure], \@gone;
            is \@sent, [], 'no success response for a partial POST';
        }
    }
};

subtest 'POST SSE needs a final request event' => sub {
    my @chunks = ({type => 'sse.request', body => 'ab', more => 1}, {type => 'sse.request', body => 'cd'});
    is read_sse_body(sub { Future->done(shift @chunks) })->get, 'abcd', 'includes final bytes';
    my $last = Future->new;
    my $first = 1;
    my $read = read_sse_body(sub {
        return $first-- ? Future->done({type => 'sse.request', more => 1, body => 'a'}) : $last;
    });
    ok !$read->is_ready, 'waiting for the rest';
    $last->fail(@gone);
    is [$read->failure], \@gone;
    like dies { read_sse_body(sub { Future->done({type => 'sse.disconnect'}) })->get }, qr/incomplete/i;
};

{
    package Local::Import;
    sub begin_work { Future->done }
    sub append { $_[0]{data} .= $_[1]; Future->done }
    sub commit { $_[0]{committed}++; Future->done }
    sub rollback { $_[0]{rolled_back}++; $_[0]{rollback} }
}

for my $case (qw(complete interrupted early rollback_failure)) {
    subtest "import with $case input" => sub {
        my $db = bless { rollback => Future->new }, 'Local::Import';
        my @events = (
            Future->done({type => 'http.request', body => 'a', more => 1}),
            $case eq 'complete' ? Future->done({type => 'http.request', body => 'z'})
                : $case eq 'early' ? Future->done({type => 'http.disconnect'}) : Future->fail(@gone),
        );
        my $call = import_upload($db, sub { shift @events });
        if ($case eq 'complete') {
            ok $call->is_done && $db->{committed} && !$db->{rolled_back};
            is $db->{data}, 'az';
            return;
        }
        ok !$call->is_ready && !$db->{committed}, 'rollback awaited';
        is $db->{rolled_back}, 1;
        if ($case eq 'rollback_failure') {
            $db->{rollback}->fail("rollback failed\n", 'storage', 34);
            is [$call->failure], ["rollback failed\n", 'storage', 34], 'rollback error reaches the caller';
            return;
        }
        $db->{rollback}->done;
        if ($case eq 'early') { like scalar $call->failure, qr/incomplete/i }
        else { is [$call->failure], \@gone }
    };
}

{
    package Local::Feed;
    sub on_end { $_[0] }
    sub remove {}
    sub is_connected { 1 }
    sub next_text { Future->done('hello') }
    sub unsubscribe { $_[0]{closed}++; $_[0]{cleanup} }
}
subtest 'an interrupted send cannot hide failed cleanup' => sub {
    my $feed = bless { cleanup => Future->new }, 'Local::Feed';
    my $call = stream_events({'pagi.connection' => $feed}, sub {
        return $_[0]{type} eq 'sse.start' ? Future->done : Future->fail(@gone);
    }, $feed);
    is $feed->{closed}, 1;
    ok !$call->is_ready;
    $feed->{cleanup}->fail("unsubscribe failed\n", 'cleanup', 11);
    is [$call->failure], ["unsubscribe failed\n", 'cleanup', 11];
};

done_testing;
