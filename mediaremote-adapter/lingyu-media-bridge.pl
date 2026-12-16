#!/usr/bin/perl
use strict;
use warnings;
use DynaLoader;

my $dylib_path = shift @ARGV or die "Missing dylib path\n";
my $action = shift @ARGV // "stream";

my $symbol_name;
if ($action eq "stream") {
    $symbol_name = "bridge_stream";
} elsif ($action eq "get") {
    $symbol_name = "bridge_get";
} else {
    die "Unknown action: $action\n";
}

my $handle = DynaLoader::dl_load_file($dylib_path, 0)
    or die "Failed to load dylib $dylib_path: " . DynaLoader::dl_error() . "\n";
my $symbol = DynaLoader::dl_find_symbol($handle, $symbol_name)
    or die "Symbol $symbol_name not found in $dylib_path\n";

DynaLoader::dl_install_xsub("main::$symbol_name", $symbol);
no strict 'refs';
&{"main::$symbol_name"}();
