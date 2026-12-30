package HTTP::Tinyish::Curl;
use strict;
use warnings;
use parent qw(HTTP::Tinyish::Base);

use IPC::Run3 qw(run3);
use File::Which qw(which);
use File::Temp ();

my %supports;
my $curl;

sub _slurp {
    open my $fh, "<", shift or die $!;
    local $/;
    <$fh>;
}

sub configure {
    my $class = shift;

    my %meta;
    $curl = which('curl');

    eval {
        run3([$curl, '--version'], \undef, \my $version, \my $error);
        if ($version =~ /^Protocols: (.*)/m) {
            my %protocols = map { $_ => 1 } split /\s/, $1;
            $supports{http}  = 1 if $protocols{http};
            $supports{https} = 1 if $protocols{https};
        }

        $meta{$curl} = $version;
    };

    \%meta;
}

sub supports { $supports{$_[1]} }

sub new {
    my($class, %attr) = @_;
    bless \%attr, $class;
}

sub request {
    my($self, $method, $url, $opts) = @_;
    $opts ||= {};

    my $temp = File::Temp->new;

    my($output, $error);
    eval {
        my @options = $self->build_options($url, $opts, \my $content);
        local $\; # run3 prints the body to a temp file
        run3 [
            $curl,
            '-X', $method,
            ($method eq 'HEAD' ? ('--head') : ()),
            @options,
            '--dump-header', $temp->filename,
            $url,
        ], \$content, \$output, \$error,
        {
            binmode_stdin  => ":raw",
            binmode_stdout => ":raw",
            binmode_stderr => ":raw",
        };
    };

    if ($@ or $?) {
        return $self->internal_error($url, $@ || $error);
    }

    my $res = { url => $url, content => $output };
    $self->parse_http_header( _slurp($temp->filename), $res );
    $res;
}

sub mirror {
    my($self, $url, $file, $opts) = @_;
    $opts ||= {};

    my $temp = File::Temp->new;
    my $tempfile = $file . int(rand(2**31));

    my($output, $error);
    eval {
        my @options = $self->build_options($url, $opts, \my $content);
        local $\; # run3 prints the body to a temp file
        run3 [
            $curl,
            @options,
            '-z', $file,
            '-o', $tempfile,
            '--dump-header', $temp->filename,
            '--remote-time',
            $url,
        ], \$content, \$output, \$error,
        {
            binmode_stdin  => ":raw",
            binmode_stdout => ":raw",
            binmode_stderr => ":raw",
        };
    };

    if ($@ or $?) {
        unlink $tempfile;
        return $self->internal_error($url, $@ || $error);
    }

    my $res = { url => $url, content => $output };
    $self->parse_http_header( _slurp($temp->filename), $res );

    if ($res->{status} eq '200') {
        rename $tempfile, $file
            or die "Error replacing $file with $tempfile: $!\n";
    }
    unlink $tempfile;
    $res;
}

sub build_options {
    my($self, $url, $opts, $content_ref) = @_;

    my @options = (
        '--silent',
        '--show-error',
        '--max-time', ($self->{timeout} || 60),
        '--user-agent', ($self->{agent} || "HTTP-Tinyish/$HTTP::Tinyish::VERSION"),
    );
    if (my $max_redirect = exists $self->{max_redirect} ? $self->{max_redirect} : 5) {
        push @options, '--location', '--max-redirs', $max_redirect;
    }

    my %headers;
    if ($self->{default_headers}) {
        %headers = %{$self->{default_headers}};
    }
    if ($opts->{headers}) {
        %headers = (%headers, %{$opts->{headers}});
    }
    $self->_translate_headers(\%headers, \@options);

    unless ($self->{verify_SSL}) {
        push @options, '--insecure';
    }

    my $content = $self->_request_content($opts);
    if (defined $content) {
        # Send the body on stdin: curl reads a leading '@' in --data as a
        # file name, and the body could exceed the argument length limit.
        push @options, '--data-binary', '@-';
        $$content_ref = $content if $content_ref;
    }

    @options;
}

sub _translate_headers {
    my($self, $headers, $options) = @_;

    for my $field (keys %$headers) {
        my $value = $headers->{$field};
        if (ref $value eq 'ARRAY') {
            push @$options, map { ('-H', "$field:$_") } @$value;
        } else {
            push @$options, '-H', "$field:$value";
        }
    }
}

1;
