package Virtualmin::Config::Plugin::MySQL;
use strict;
use warnings;
no warnings qw(once);
use parent 'Virtualmin::Config::Plugin';

our $config_directory;
our (%gconfig, %miniserv);

my $log = Log::Log4perl->get_logger("virtualmin-config-system");

sub new {
  my ($class, %args) = @_;

  # inherit from Plugin
  my $self = $class->SUPER::new(name => 'MySQL', %args);

  return $self;
}

# Correct Webmin's MariaDB defaults when MySQL was selected on Ubuntu.
sub configure_mysql_commands {
  return if has_command('/usr/bin/mariadb');
  my %mysql = map { $_ => has_command("/usr/bin/$_") }
    qw(mysql mysqladmin mysqldump mysqlimport mysqlshow);
  return unless $mysql{'mysql'} && $mysql{'mysqladmin'};
  $mysql{'start_cmd'} = 'systemctl start mysql';
  $mysql{'stop_cmd'} = 'systemctl stop mysql';

  my %mariadb = (
    mysql => '/usr/bin/mariadb', mysqladmin => '/usr/bin/mariadb-admin',
    mysqldump => '/usr/bin/mariadb-dump', mysqlimport => '/usr/bin/mariadb-import',
    mysqlshow => '/usr/bin/mariadb-show',
    start_cmd => 'systemctl start mariadb', stop_cmd => 'systemctl stop mariadb',
  );
  my $file = "$config_directory/mysql/config";
  lock_file($file) or die "Cannot lock $file: $!";
  eval {
    my %config;
    read_file($file, \%config) or die "Cannot read $file: $!";
    if (!$config{'host'} || $config{'host'} eq 'localhost') {
      # Replace only stock commands with installed equivalents.
      my @keys = grep { $mysql{$_} && $config{$_} eq $mariadb{$_} } keys %config;
      @config{@keys} = @mysql{@keys};
      save_module_config(\%config, 'mysql') if @keys;
    }
  };
  my $err = $@;
  unlock_file($file);
  die $err if $err;
}

# Enable the installed database service and start it if needed.
sub actions {
  my $self = shift;

  $self->use_webmin();

  $self->spin();
  eval {
    local $main::error_must_die = 1;
    foreign_require("init");
    if (init::action_status("mariadb")) {
      init::enable_at_boot("mariadb");
    }
    elsif ($gconfig{'os_type'} eq "freebsd" || init::action_status("mysql")) {
      init::enable_at_boot("mysql");
      configure_mysql_commands() if $gconfig{'real_os_type'} =~ /ubuntu/i;
    }
    else {
      init::enable_at_boot("mysqld");
    }
    foreign_require("mysql");
    if (!mysql::is_mysql_running()) {
      my $err = mysql::start_mysql();
      die "Failed to start MySQL/MariaDB: $err" if ($err);
    }
    $self->done(1);
  };
  if ($@) {
    $log->error("Error configuring MySQL/MariaDB: $@");
    $self->done(0);
  }
}

1;
