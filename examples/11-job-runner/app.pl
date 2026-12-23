#!/usr/bin/env perl

use v5.40;

use Future::AsyncAwait;
use File::Basename;
use File::Spec;

use JobRunner::Worker qw(start_worker stop_worker);
use JobRunner::HTTP;
use JobRunner::SSE;
use JobRunner::WebSocket;

my $public = File::Spec->catdir(dirname(__FILE__), 'public');

my %handlers = (
    http      => JobRunner::HTTP::handler($public),
    sse       => JobRunner::SSE::handler(),
    websocket => JobRunner::WebSocket::handler(),
    lifespan  => \&_handle_lifespan,
);

my $app = async sub ($scope, $receive, $send) {
    my $handle = $handlers{$scope->{type}} or die "Unsupported scope type: $scope->{type}";
    await $handle->($scope, $receive, $send);
};

async sub _handle_lifespan ($scope, $receive, $send) {
    await $receive->();  # lifespan.startup
    try {
        start_worker(3);
    } catch ($error) {
        return await $send->({ type => 'lifespan.startup.failed', message => "$error" });
    }
    warn "[lifespan] Job Runner started (worker concurrency: 3)\n";
    await $send->({ type => 'lifespan.startup.complete' });

    await $receive->();  # lifespan.shutdown
    try {
        await stop_worker();
    } catch ($error) {
        return await $send->({ type => 'lifespan.shutdown.failed', message => "$error" });
    }
    warn "[lifespan] Job Runner stopped\n";
    return await $send->({ type => 'lifespan.shutdown.complete' });
}

$app;
