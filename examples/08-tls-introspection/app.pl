use v5.40;
use Future::AsyncAwait;
use JSON::MaybeXS ();

async sub app ($scope, $receive, $send) {
    if ($scope->{type} eq 'lifespan') {
        await $receive->();  # lifespan.startup
        await $send->({ type => 'lifespan.startup.complete' });

        await $receive->();  # lifespan.shutdown
        return await $send->({ type => 'lifespan.shutdown.complete' });
    }

    die "Unsupported scope type: $scope->{type}" unless $scope->{type} eq 'http';

    my $tls = $scope->{extensions}{tls};
    my $body = 'TLS details unavailable';
    if ($tls) {
        $body = "TLS info:\n" . JSON::MaybeXS->new->utf8->pretty->encode({
            tls_version  => defined $tls->{tls_version} ? sprintf('0x%04x', $tls->{tls_version}) : undef,
            cipher_suite => defined $tls->{cipher_suite} ? sprintf('0x%04x', $tls->{cipher_suite}) : undef,
            client_cert  => $tls->{client_cert_name},
        });
    }

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    await $send->({ type => 'http.response.body', body => $body, more => 0 });
}

\&app;
