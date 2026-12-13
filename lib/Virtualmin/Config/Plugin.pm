package Virtualmin::Config::Plugin;
use strict;
use warnings;
use 5.010_001;
use POSIX;
use Virtualmin::Config;
use Cwd;
use Time::HiRes qw( sleep );
use feature 'state';
use Term::ANSIColor qw(:constants colored);
use utf8;
use open ':std', ':encoding(UTF-8)';

our $error_must_die         = 1;

my $log = Log::Log4perl->get_logger("virtualmin-config-system");

sub new {
  my ($class, %args) = @_;

  my $self = {
    name    => $args{name},
    depends => $args{depends},
    total   => $args{total},
    bundle  => $args{bundle},
    log     => $args{log},
  };
  bless $self, $class;

  return $self;
}

# Plugin short name, used in config definitions
sub name {
  my ($self, $name) = @_;
  if ($name) { $self->{name} = $name }
  return $self->{name};
}

# Return a ref to an array of plugins that have to run before this one.
# Dep resolution is very stupid. Don't do anything complicated.
sub depends {
  my ($self, $name) = @_;
  if ($name) { $self->{depends} = shift }
  return $self->{depends};
}

# Total number of plugins being run for running count
sub total {
  my ($self, $total) = @_;
  if ($total) { $self->{total} = shift }
  return $self->{total};
}

sub bundle {
  my ($self, $bundle) = @_;
  if ($bundle) { $self->{bundle} = shift }
  return $self->{bundle};
}

sub spin {
  state $count = 1;
  my $self    = shift;
  my $name    = $self->name();
  my $message = shift // "Configuring " . format_plugin_name($name);
  $log->info($message);
  spinner("new");
  $message
    = "["
    . YELLOW
    . $count
    . RESET . "/"
    . GREEN
    . $self->total()
    . RESET . "] "
    . $message;
  $count++;
  
  print $message;
  print "\e[K";      # Clear to end of line (removes any garbage)
  print "\e[77G";    # Move cursor to column 77
  
  spinner("auto_start");
}

# Record the result for bundle monitoring and update the progress indicator.
sub done {
  my $self = shift;
  my $res  = shift;
  $self->{configured} = $res == 1;
  spinner('auto_done');
  if ($res == 1) {

    # Success!
    $log->info("Succeeded");
    spinner("ok");
  }
  elsif ($res == 2) {

    # Not quite OK
    $log->warn("Non-fatal error");
    spinner("meh");
  }
  else {
    # Failure!
    $log->warn("Failed");
    spinner("nok");
  }
}

sub root {
  my $self = shift;

  $ENV{'WEBMIN_CONFIG'} ||= "/etc/webmin";
  $ENV{'WEBMIN_VAR'}    ||= "/var/webmin";
  $ENV{'MINISERV_CONFIG'} = $ENV{'WEBMIN_CONFIG'} . "/miniserv.conf";
  open(my $CONF, "<", "$ENV{'WEBMIN_CONFIG'}/miniserv.conf") || die RED,
    "Failed to open miniserv.conf", RESET;
  my $root;
  while (<$CONF>) {
    if (/^root=(.*)/) {
      $root = $1;
    }
  }
  close($CONF);
  $root ||= "/usr/libexec/webmin";

  return $root;
}

sub use_webmin {
  my $self = shift;
  state %pkg_ready;
  my $pkg = caller;
  
  die "Bad caller package: $pkg" if $pkg !~ /^[A-Za-z_]\w*(?:::\w+)*$/;
  
  return 1 if $pkg_ready{$pkg}++;
  
  my $root = $self->root();
  my $cwd  = Cwd::getcwd();
  
  chdir($root) || die "chdir($root) failed: $!";
  $0 = "$root/virtual-server/config-system.pl";
  push(@INC, $root) unless grep { $_ eq $root } @INC;
  my $vroot = "$root/vendor_perl";
  push(@INC, $vroot) unless grep { $_ eq $vroot } @INC;
  
  my $code = <<"EOF";
package $pkg;
our \$trust_unknown_referers = 1;
require WebminCore;
WebminCore->import();
{
  no warnings 'redefine';
  *WebminCore::error_stderr = sub { return; };
}
init_config();
1;
EOF
  
  my $ok  = eval $code;
  my $err = $@;
  chdir($cwd) || die "chdir($cwd) failed: $!";
  die "Failed to initialize Webmin core: $err" if !$ok;
  
  return 1;
}

# format_plugin_name(plugin-name)
# Alters plugin name depending on the system software
sub format_plugin_name {
  my $name = shift;

  # Variations of database
  my $db = -x "/usr/bin/mariadb" ? "MariaDB" : "MySQL";
  if ($name eq 'MySQL') {
    $name = $db;
  }

  # SSL for hostname
  if ($name eq 'SSL') {
    $name = "SSL for the hostname";
  }

  # Fail2banFirewalld
  if ($name eq 'Fail2banFirewalld') {
    $name = "Fail2ban";
  }
  return $name;
}

# logsystem(command)
# Similar to system() or backticks but with logging.
# Runs a single system command, and returns the result code.
sub logsystem {
  my $self = shift;
  my $cmd  = shift;

  my $res = `$cmd 2>&1` // "[]";
  $log->info("Code: $? Result: $res");
  return $?;
}

# Run a Webmin init action and verify that it reached the requested state.
sub run_service_action {
  my ($self, $action, $service) = @_;

  my %actions = (
    start   => \&init::start_action,
    stop    => \&init::stop_action,
    restart => \&init::restart_action,
  );
  my $handler = $actions{$action}
    || die "Unsupported service action '$action'";
  my ($ok, $output) = $handler->($service);

  # Some Webmin start helpers can lose the service command's exit status while
  # collecting diagnostics, so verify the runtime state when it is available.
  if ($ok) {
    my $status = init::status_action($service);
    if (defined($status) &&
        (($action eq 'stop' && $status == 1) ||
         ($action ne 'stop' && $status == 0))) {
      $ok = 0;
      $output = $action eq 'stop'
        ? "$service is still running"
        : "$service is not running";
    }
  }
  return 1 if ($ok);

  $output //= '';
  $output =~ s/^\s+|\s+$//g;
  die "Failed to $action $service" . ($output ? ": $output" : '');
}

sub spinner {
  my ($cmd) = @_;
  state $slastsize = 3;
  state $pos       = 1;
  state $schild;
  state $whitecolor;

  # Do we have shades of white?
  if (!$whitecolor) {
    my $colors = `tput colors 2>&1`;
    $whitecolor = 'white';
    $whitecolor = 'bright_white' if ($colors && $colors > 8);
  }

  # Is new spinner
  if ($cmd eq 'new') {
    kill 'KILL', $schild if $schild;
    $schild = undef;
    $slastsize = 3;
    $pos = 1;
    return;
  }

  my $sseq = [qw(▒▒▒ █▒▒ ██▒ ███ ▒██ ▒▒█ ▒▒▒)];
  my $sbksp = chr(0x08);
  my $start = sub {
    print "\x1b[?25l";
    $slastsize = 3;
    print colored("$sseq->[0]", 'cyan');
  };
  my $done = sub { print "\x1b[?25h"; };
  my $ok   = sub { print "\e[77G\e[K"; say colored(" ✔ ", "$whitecolor on_green"); };
  my $meh  = sub { print "\e[77G\e[K"; say colored(" ⚠ ", "$whitecolor on_yellow"); };
  my $nok  = sub { print "\e[77G\e[K"; say colored(" ✘ ", "$whitecolor on_red"); };

  my $next = sub {
    print $sbksp x $slastsize;
    print colored("$sseq->[$pos]", 'cyan');
    $pos       = ++$pos % scalar @{$sseq};
    $slastsize = length($sseq->[$pos]);
  };

  # Fork and run spinner asynchronously, until signal received.
  my $auto_start = sub {
    my $ppid = $$;
    system('stty -echo 1>/dev/null 2>&1');
    my $pid  = fork();
    die("Failed to fork progress indicator.\n") unless defined $pid;

    if ($pid) {    # Parent
      $schild = $pid;
      return;
    }
    else {         # Kid stuff
      &$start();
      my $exists;
      while (1) {
        sleep 0.2;
        &$next();

        # Check to be sure parent is still running, if not, die
        $exists = kill 0, $ppid;
        unless ($exists) {
          &$done();
          exit 0;
        }
        $exists = "";
      }
      exit 0;    # Should never get here?
    }
  };

  my $auto_done = sub {
    kill 'KILL', $schild if $schild;
    system('stty echo 1>/dev/null 2>&1');
    POSIX::waitpid($schild, 0) if $schild;
    $schild = undef;
    &$done();
  };

  &$auto_start() if ($cmd eq 'auto_start');
  &$auto_done()  if ($cmd eq 'auto_done');
  &$ok()         if ($cmd eq 'ok');
  &$meh()        if ($cmd eq 'meh');
  &$nok()        if ($cmd eq 'nok');
}

sub add_postinstall_message {
  my ($self, $msg, $logger) = @_;

  $self->use_webmin();

  $msg    = '' if !defined $msg;
  $logger = '' if !defined $logger;

  $logger ||= 'log_warning';

  my $log = $self->{log};
  require File::Basename;
  my $dir  = File::Basename::dirname($log);
  my $file = "$dir/virtualmin-config-postinstall-messages.log";

  # Delete message file before starting
  state $log_file_initialized;
  if (!$log_file_initialized++) {
    unlink($file) if -e $file;
  }

  my $line = "$msg|$logger\n";

  # Append to file
  my $old = read_file_contents($file) || '';
  my $new = $old . $line;
  write_file_contents($file, $new);
  return 1;
}

1;
