package main

import (
	"database/sql"
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"testing"
)

// The tests run against a real Postgres: a throwaway cluster started once
// for the run, in a temp dir, reached over its unix socket only. Each test
// gets a fresh database with schema.sql applied by the superuser, and the
// page connects as admin_page, so the grants are what production has.

//go:embed schema.sql
var schemaSQL string

var (
	pgDir   string // the cluster's socket directory
	pgCount atomic.Int64
)

func TestMain(m *testing.M) { os.Exit(withPostgres(m)) }

func withPostgres(m *testing.M) int {
	if _, err := exec.LookPath("initdb"); err != nil {
		fmt.Fprintln(os.Stderr, "these tests need Postgres's initdb and pg_ctl on PATH: run them in `nix develop`")
		return 1
	}
	// os.MkdirTemp, not t.TempDir: a unix socket path must fit in 107 bytes.
	dir, err := os.MkdirTemp("", "admin-pg")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer os.RemoveAll(dir)
	data := filepath.Join(dir, "data")
	run := func(name string, args ...string) error {
		out, err := exec.Command(name, args...).CombinedOutput()
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n%s", name, err, out)
		}
		return err
	}
	if run("initdb", "-D", data, "-U", "postgres", "--auth=trust", "--no-sync", "-E", "UTF8") != nil {
		return 1
	}
	if run("pg_ctl", "-D", data, "-l", filepath.Join(dir, "log"), "-w", "-o",
		"-k "+dir+" -c listen_addresses='' -c fsync=off", "start") != nil {
		return 1
	}
	defer run("pg_ctl", "-D", data, "-m", "immediate", "stop")
	pgDir = dir
	// As postgresql-admin-setup makes it. This cluster trusts every local
	// connection, so the password is production's concern only.
	if err := superExec("postgres", `CREATE ROLE admin_page LOGIN`); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return m.Run()
}

// superExec runs statements in database db as the superuser.
func superExec(db, statements string) error {
	conn, err := sql.Open("pgx", "host="+pgDir+" dbname="+db+" user=postgres")
	if err != nil {
		return err
	}
	defer conn.Close()
	_, err = conn.Exec(statements)
	return err
}

// testDB makes a fresh database with the schema and returns its name and
// the page's DSN for it.
func testDB(t *testing.T) (name, dsn string) {
	t.Helper()
	name = fmt.Sprintf("test%d", pgCount.Add(1))
	if err := superExec("postgres", "CREATE DATABASE "+name); err != nil {
		t.Fatal(err)
	}
	if err := superExec(name, schemaSQL); err != nil {
		t.Fatal(err)
	}
	return name, "host=" + pgDir + " dbname=" + name + " user=admin_page"
}
