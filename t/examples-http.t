use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

my %app;
for my $id (qw(01 03 06 07 08 12)) {
    next if $id eq '08' && !eval { require JSON::MaybeXS; 1 };
    next if $id eq '12' && !eval { require HTML::Escape; require URI::Escape; require WWW::Form::UrlEncoded; 1 };
    my ($file) = glob "$FindBin::Bin/../examples/$id-*/app.pl";
    $app{$id} = eval "package Example$id; do \$file" or die "$id: $@ $!";
}

sub events {
    my ($id, $scope, @chunks) = @_;
    my @sent;
    my $call = $app{$id}->({type => 'http', method => 'POST', path => '/', %$scope}, sub {
        die "unexpected request body read\n" unless @chunks;
        my $body = shift @chunks;
        return Future->done({type => 'http.disconnect'}) unless defined $body;
        Future->done({type => 'http.request', body => $body, more => @chunks ? 1 : 0});
    }, sub { push @sent, $_[0]; Future->done });
    $call->get;
    return \@sent;
}

sub response { events(@_)->[-1]{body} }

subtest '03 echoes only a complete body' => sub {
    is response('03', {}, ''), 'No body provided';
    is response('03', {}, 'hel', 'lo'), 'You sent: hello';
    like dies { events('03', {}, 'hel', undef) }, qr/incomplete/i,
        'a clean end before the last body chunk is incomplete input';
    my @reads = (Future->done({type => 'http.request', body => 'hel', more => 1}), Future->new);
    my $last = $reads[-1];
    my $call = $app{'03'}->({type => 'http'}, sub { shift @reads }, sub { die "partial echo" });
    $last->fail("upload cut short\n", 'pagi.disconnected', 'client_closed');
    is [$call->failure], ["upload cut short\n", 'pagi.disconnected', 'client_closed'],
        'the transaction owner sees the failed read';
};

subtest 'HTTP responses that only need the scope never read a POST body' => sub {
    is response('01', {}), 'Hello from PAGI';
    is response('06', {state => {greeting => 'Hi'}}), 'Hi via shared state';
    SKIP: {
        skip 'TLS example requires JSON::MaybeXS', 1 unless $app{'08'};
        is response('08', {extensions => {}}), 'Connection is not using TLS';
    }
};

subtest '07 flushes only between lines and only when supported' => sub {
    for my $flush (0, 1) {
        my $sent = events('07', {extensions => $flush ? {fullflush => {}} : {}});
        my @order = map { $_->{body} // $_->{type} } @$sent;
        my @between = $flush ? ('http.fullflush') : ();
        is \@order, ['http.response.start', "Line 1\n", @between, "Line 2\n", @between, "Line 3\n"];
        is [map { $_->{more} } grep { exists $_->{body} } @$sent], [1, 1, 0];
    }
};

subtest '12 echoes UTF-8 from the path, query string or POST body' => sub {
    plan skip_all => 'install the dependencies in examples/12-utf8/cpanfile' unless $app{'12'};
    like response('12', {path => '/echo/path'}), qr/Echo \(from path\)/;
    like response('12', {query_string => 'text=query'}), qr/Echo \(from query string\)/;
    like response('12', {method => 'GET'}), qr/<form method="POST"/;
    like response('12', {}, 'text=%CE', '%BB'), qr/U\+03BB/;
    like response('12', {}, 'context=no&text=a%2Bb+c&tail=no'), qr/>a\+b c<\/pre>/;
    like response('12', {query_string => 'context=no&text=%3Ca%26b%3E'}), qr/>&lt;a&amp;b&gt;<\/pre>/;

    my $page = response('12', {query_string => 'te%78t=%3C%F0%9F%94%A5%26%3E&text=second'});
    like $page, qr{>&lt;\xF0\x9F\x94\xA5&amp;&gt;</pre>}, 'escape the first text field for HTML';
    like $page, qr{Characters: 4 \| UTF-8 bytes: 7}, 'count the original text';
    like $page, qr{href="/echo/%F0%9F%94%A5"}, 'quote the UTF-8 bytes in a sample link';
};

done_testing;
