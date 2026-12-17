use strict;
use warnings;
use Test::More;
use Virtualmin::Config::Plugin::MySQL;

# Webmin's MySQL module defaults on Ubuntu 26.04.
my %defaults = (
  mysql => '/usr/bin/mariadb', mysqladmin => '/usr/bin/mariadb-admin',
  mysqldump => '/usr/bin/mariadb-dump', mysqlimport => '/usr/bin/mariadb-import',
  mysqlshow => '/usr/bin/mariadb-show', max_dbs => 73,
  start_cmd => 'systemctl start mariadb', stop_cmd => 'systemctl stop mariadb',
);
my %saved = %defaults;
my (%loaded, $locked, $result, $mariadb, $writes);
my %clients = map { $_ => "/usr/bin/$_" } qw(mysql mysqladmin mysqldump mysqlimport mysqlshow);
my %installed = map { $_ => 1 } values %clients;
my %expected = (%clients, max_dbs => 73,
  start_cmd => 'systemctl start mysql', stop_cmd => 'systemctl stop mysql');

# Capture what Webmin sees when the plugin loads the database module.
{
  package Virtualmin::Config::Plugin::MySQL;
  our $config_directory = '/etc/webmin';
  our %gconfig = (os_type => 'debian-linux', real_os_type => 'Ubuntu Linux');
  sub use_webmin {}
  sub spin {}
  sub done { $result = $_[1] }
  sub has_command { $installed{$_[0]} ? $_[0] : undef }
  sub lock_file { $locked = $_[0] }
  sub unlock_file { undef $locked }
  sub read_file { %{$_[1]} = %saved; return 1 }
  sub save_module_config {
    die 'Missing lock' unless $locked eq "/etc/webmin/$_[1]/config";
    %saved = %{$_[0]};
    ++$writes;
  }
  sub foreign_require { %loaded = %saved if $_[0] eq 'mysql' }
  sub init::action_status { $_[0] eq 'mysql' || $mariadb }
  sub init::enable_at_boot {}
  sub mysql::is_mysql_running { 1 }
}

my $plugin = Virtualmin::Config::Plugin::MySQL->new();
$plugin->actions();
is($result, 1, 'a running MySQL server is configured successfully');
is_deeply(\%loaded, \%expected, 'Webmin loads the MySQL commands on the first run');
ok(!$locked, 'the configuration lock is released');
$plugin->actions();
is($writes, 1, 'repeating setup leaves the corrected configuration alone');

%saved = (%defaults, mysqlshow => '/opt/mysqlshow', stop_cmd => '/opt/stop-db');
delete $installed{'/usr/bin/mysqlimport'};
$plugin->actions();
is_deeply(\%saved, { %expected, mysqlshow => '/opt/mysqlshow', stop_cmd => '/opt/stop-db',
  mysqlimport => $defaults{mysqlimport} }, 'preserve custom commands and skip missing tools');

%saved = (%defaults, host => 'db.example.com');
$plugin->actions();
is_deeply(\%saved, { %defaults, host => 'db.example.com' }, 'leave remote databases alone');

%saved = %defaults;
{
  local $Virtualmin::Config::Plugin::MySQL::gconfig{'real_os_type'} = 'Debian Linux';
  $plugin->actions();
  is_deeply(\%saved, \%defaults, 'leave Debian settings alone even with MySQL installed');
}
$mariadb = 1;
$plugin->actions();
is_deeply(\%saved, \%defaults, 'MariaDB keeps its commands even with a mysql service alias');

done_testing();
