// This target has no API: it takes effect only through the load-time constructor in TestShellIsolation.c,
// by being linked into the test bundle; nobody needs to import it.
//
// This header exists only because SwiftPM requires a C target to have a public-header directory (include/),
// and git does not track empty directories.
