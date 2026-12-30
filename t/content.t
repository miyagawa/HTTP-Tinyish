use strict;
use warnings;
use Test::More;
use HTTP::Tinyish;
use IO::Socket::INET;
use File::Temp qw(tempdir);
use Config;

plan skip_all => "fork is not reliable on $^O" if $^O eq 'MSWin32';
plan skip_all => "fork is not available" unless $Config{d_fork};

# Talk to the loopback server directly, not through a proxy
delete @ENV{qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY)};
$ENV{no_proxy} = $ENV{NO_PROXY} = '127.0.0.1';

my $server = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 5,
    ReuseAddr => 1,
) or plan skip_all => "Can't open a loopback socket: $!";
my $port = $server->sockport;

# An HTTP server that echoes the request body back
my $parent = $$;
my $pid = fork;
plan skip_all => "Can't fork: $!" unless defined $pid;
if ($pid == 0) {
    alarm 300; # don't outlive a test run that died
    $SIG{PIPE} = 'IGNORE'; # a client may give up before the response
    while (my $c = $server->accept) {
        binmode $c;
        my $header = '';
        while (defined(my $line = <$c>)) {
            $header .= $line;
            last if $line =~ /^\x0d?\x0a$/;
        }
        my $body = '';
        if ($header =~ /^Content-Length:\s*(\d+)/mi) {
            read $c, $body, $1;
        } elsif ($header =~ /^Transfer-Encoding:\s*chunked/mi) {
            while (defined(my $line = <$c>)) {
                last unless $line =~ /^([0-9a-fA-F]+)/;
                my $size = hex $1;
                if ($size == 0) {
                    while (defined(my $trailer = <$c>)) {
                        last if $trailer =~ /^\x0d?\x0a$/;
                    }
                    last;
                }
                my $chunk;
                read $c, $chunk, $size;
                $body .= $chunk;
                <$c>; # CRLF after the chunk
            }
        }
        print $c "HTTP/1.1 200 OK\x0d\x0a",
                 "Content-Type: application/octet-stream\x0d\x0a",
                 "Content-Length: ", length($body), "\x0d\x0a",
                 "Connection: close\x0d\x0a\x0d\x0a",
                 $body;
        close $c;
    }
    exit 0;
}
close $server;

# configure_backend hides load errors, so check that these compile
require_ok "HTTP::Tinyish::$_" for qw(Curl Wget HTTPTiny);

END {
    if ($pid && $$ == $parent) {
        local $?; # keep the test's exit status
        kill 'KILL', $pid; # TERM may be ignored, as under nohup
        waitpid $pid, 0;
    }
}

my $dir = tempdir(CLEANUP => 1);
my $secret_file = "$dir/secret.txt";
{
    open my $fh, ">", $secret_file or die $!;
    print $fh "LOCAL FILE CONTENT";
}

my $url = "http://127.0.0.1:$port/echo";

my @backends = $ENV{TEST_BACKEND}
  ? map "HTTP::Tinyish::$_", split(",", $ENV{TEST_BACKEND})
  : @HTTP::Tinyish::Backends;

my $tested;
for my $backend (@backends) {
    $HTTP::Tinyish::PreferredBackend = $backend;
    my $config = HTTP::Tinyish->configure_backend($backend);
    next unless $config && $backend->supports('http');
    $tested++;

    diag "Testing with $backend";

    my $post = sub {
        my $content = shift;
        HTTP::Tinyish->new(timeout => 10)->post($url, {
            headers => { 'Content-Type' => 'application/octet-stream' },
            content => $content,
        });
    };

    my $res = $post->("\@$secret_file");
    is $res->{status}, 200, "$backend: status for '\@file' body";
    is $res->{content}, "\@$secret_file", "$backend: '\@file' body is sent as is";

    $res = $post->("0");
    is $res->{status}, 200, "$backend: status for '0' body";
    is $res->{content}, "0", "$backend: '0' body is sent";

  SKIP: {
        # HTTP::Tiny before 0.064 omits the empty line after the last chunk
        skip "HTTP::Tiny $HTTP::Tiny::VERSION sends broken chunked bodies", 2
          if $backend =~ /HTTPTiny/ && !eval { HTTP::Tiny->VERSION('0.064') };
        my @chunks = ("0", "1", "0");
        $res = $post->(sub { shift @chunks });
        is $res->{status}, 200, "$backend: status for coderef body";
        is $res->{content}, "010", "$backend: coderef body with '0' chunks is sent";
    }

    $res = $post->("foo\x0d\x0abar\x00baz");
    is $res->{status}, 200, "$backend: status for binary body";
    is $res->{content}, "foo\x0d\x0abar\x00baz", "$backend: binary body is sent as is";

    {
        local $\ = "\n";
        $res = $post->("0");
    }
    is $res->{content}, "0", "$backend: output record separator is not added to the body";
}

pass "no backend available" unless $tested;

done_testing;
