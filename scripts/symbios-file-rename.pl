#!/usr/bin/perl -w

# symbios-file-rename.pl - Apply Perl substitution rules to file and dir names.
# General SymbiOS helper extracted from the media-tools toolchain. The rename
# behaviour (including the undo log) is unchanged from the legacy gtc-rename.

# === Strict Perl ===
use strict;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use Cwd qw(abs_path);

# === Initialize vars ===
use vars qw/*name *dir *opt_h *opt_p *path *opt_v *verb *opt_r *opt_R *regex *sim *opt_s *files *opt_u *g_rules_file *g_script_dir/;
*name=*File::Find::name;
*dir=*File::Find::dir;

# Long help must work before Getopt::Std sees an unknown option.
if (grep { $_ eq '--help' } @ARGV) {
  usage();
}

# === Parse Commandline ===
# Clear vars
$opt_p="";
$opt_r="";
$opt_R="";
$opt_u="";
$g_rules_file="";
# Resolve the helper before the script chdirs into the rename target.
$g_script_dir=dirname(abs_path($0));
END {
  unlink($g_rules_file) if (defined($g_rules_file) && $g_rules_file ne "" && -e $g_rules_file);
}
# Get the Options
use Getopt::Std;
unless (getopts('hvp:r:R:su:')) {
  print STDERR "Invalid option\n";
  usage(2);
}

# Run help/usage?
usage() if ($opt_h);

# Be verbose?
$verb=1 if ($opt_v);

# Simulating?
$sim=0;
if ($opt_s) {
 print "Only simulating - Not really renaming...\n";
 $sim=1;
}

# Shall I undo something?
if ($opt_u) {
 # Test if the undo-file is existing
 if (-f $opt_u) {
  # Open and read it
  use File::ReadBackwards;
  my $line = File::ReadBackwards->new($opt_u) || die "Could not open $opt_u: $!" ;
  until ( $line->eof ) {
   my $undo=$line->readline;
   # ...remove newline
   chomp($undo);
   # Get the two filenames
   my @undo=split(" \/\/\/ ", $undo);
   my $source=$undo[0];
   my $target=$undo[1];
   # Rename it
   print "Undo Renaming '$source' to '$target'\n";
   rename($source, $target) || warn "Could not rename $source to $target: $!\n" unless $sim;
  }
  # End prof if there are no more renamings
  exit 0 unless $opt_p;
 }
 else {
  die "You have to specify a valid unod-file if you want to undo a action\n";
 }
}


# Get path from cmdline
if (-d $opt_p) {
 $path=$opt_p;
 # Get absolute path
 chdir($path) || die "Count not change to $path: $!";
 use Cwd;
 $path=getcwd;
 print "Using path $path\n" if $verb;
}
else {
 print "ERROR: No or non existing Path $opt_p specified...\n\n";
 usage();
}

# Resolve named SymbiOS rules through the settings helper. The generated code
# is written to a temporary file because the legacy engine uses do() on a rule
# file and some rule lists rely on loop control statements.
if ($opt_R ne "" && $opt_r ne "") {
 die "Use either -r or -R, not both\n";
}
if ($opt_R ne "") {
 my @f_selectors=split(/,/, $opt_R);
 foreach my $f_selector (@f_selectors) {
  die "Invalid rule selector '$f_selector'\n"
    unless ($f_selector =~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/);
 }
 my $f_helper=$g_script_dir . "/symbios-rename-rules.sh";
 die "Missing rename rule helper $f_helper\n" unless (-x $f_helper);
 my ($f_fh, $f_tmp)=tempfile("symbios-rename-XXXXXX", TMPDIR => 1, UNLINK => 0);
 $g_rules_file=$f_tmp;
 open(my $f_rules, "-|", $f_helper, "resolve", @f_selectors)
  || die "Cannot run $f_helper: $!\n";
 local $/;
 my $f_code=<$f_rules>;
 close($f_rules) || die "Cannot resolve rename rules: helper failed\n";
 print $f_fh $f_code;
 close($f_fh) || die "Cannot write $g_rules_file: $!\n";
 $regex=$g_rules_file;
 print "Using named rules $opt_R\n" if $verb;
}
# Get regex file from cmdline
elsif (-f $opt_r) {
 $regex=$opt_r;
 print "Using regex-file $regex\n" if $verb;
}
else {
 print "ERROR: No or non existing regexfile $opt_r specified...\n\n";
 usage();
}

# === Prepare Undo/Log-File ===
# Create Undo/Log file
my $undo;
unless ($sim) {
 mkdir($ENV{HOME} . "/.gtc-rename",0700) unless ( -d $ENV{HOME} . "/.gtc-rename" );
 use POSIX qw/strftime/;
 $undo=$ENV{HOME} . '/.gtc-rename/gtc-rename-undo-' . strftime('%Y-%m-%d-%H-%M-%S',localtime) . '-PID-' . $$;
 open(UNDORENAME, ">$undo") || die "ERROR: Can't open Undo $undo file: $!";
}
# === Find files ===
use File::Find();
use File::Basename;
print "Searching files...\n" if $verb;
File::Find::find({wanted => \&files}, $path);
print "\n" if $verb;
@files=reverse(@files);
use File::Basename;
foreach my $file (@files) {
 s_rename($file);
}

# === Close Undo-Log ===
unless ($sim) {
 close(UNDORENAME);
 # Remove undo-file if it is empty
 unlink $undo unless (-s $undo);
}

# === Put files in array ===
sub files {
 print "." if $verb;
 return 0 if ($name eq $path);
 push(@files,$name);
}

# === Rename files ===
sub s_rename {
 # Get the name
 my $name=shift;
 print "thinking about '$name'...\n" if $verb;
 # Get the file ($_) and the path ($d) name
 $_=basename($name);
 our $d=dirname($name);
 # Run the regex-file
 do $regex;
 # Remove very bad newlines
 s/\n/_/g;
 # put the new path/name back together
 my $n=$d . "/" . $_;
 # If the filename has changed
 unless ($n eq $name) {
  # Check if the target file exists
  if (-e $n) {
   warn "ERROR: Can't rename file ($name) because the target ($n) already exists";
  }
  else {
   # Rename file and write the log
   print "Renaming '$name' to '$n'\n" if (($verb) || ($sim));
   rename($name, $n) || warn "ERROR: Renaming from $name to $n failed: $!\n" unless $sim;
   # remove bad newline in the old filename if exists
   $name=~s/\n/_/g;
   print UNDORENAME "$n /// $name\n" unless $sim;
  }
 }
}

# === Help ===
sub usage {
 my $f_code = @_ ? shift : 0;
 print "Usage:
=====
 $0 --help
 $0 -p /path/to/rename -r /path/to/regex-file [-v] [-s]
 $0 -p /path/to/rename -R name[,name...] [-v] [-s]
 $0 -u /path/to/undo-file [-p /path/to/rename] [-s]

Overview:
=========
This renames all filesnames (and dirs) in a specified path with specified Regex'es in a specified regex-file.
For e.g. to rename change the character a in all filenames to b and y into z you can create a regex file e.g. /tmp/rename with the following lines:
s/a/b/g;
s/y/z/g;
Then you run this command with the following options:
$0 -p /path/in/which/you/want/to/rename -r /tmp/rename

To replace all special characters then the latin alphabet and numbers with _ you can put this in your regex-file:
s/[^a-zA-Z0-9]/_/g;

You can use all substitutions perl can do an of course your own per code in the regex file.
With -R the rules are read from SymbiOS Settings -> Rename instead of a file;
each selector is a rule name, or a purpose when no rule has that name.

Options:
========
-h\t-> This help/usage (exit 0)
--help\t-> This help/usage (exit 0)
-p path\t-> The path in which you want to rename all files
-r file\t-> The file with your Substuitutions (mutually exclusive with -R)
-R names\t-> Comma-separated SymbiOS rule names or purposes from Settings -> Rename
-v\t-> Be verbose
-s\t-> Dry (simulation) run
-u file\t-> Undo a job. You have to specify an undo file. The undo-files are in the .gtc-rename in yout homedir: ~/.gtc-rename

Exit codes: 0 ok/help, 1 technical error, 2 usage error
";
 exit $f_code;
}
