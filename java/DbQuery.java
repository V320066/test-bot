/*
 * DbQuery.java - run ONE read-only SQL statement and print the rows.
 *
 * Usage: DbQuery <jdbcUrl> <user> <sql> [<bind> ...]
 * The password is read from STDIN (first line) so it never appears on a
 * command line. Every <bind> is set as a String on the statement's '?'
 * placeholders, in order.
 *
 * Why this exists next to DbCheck: DbCheck only answers "is this value in
 * that column?" - an existence oracle. Driving a shipment to an operational
 * status needs VALUES back out of the TMS load database: the SystemLoadID
 * for a shipment, its CUR_OPTLSTAT_ID, its carrier. That is a plain SELECT
 * with a result set, which is what this prints.
 *
 * READ-ONLY, enforced two ways: the statement must begin with SELECT or WITH
 * (after leading whitespace and comments) and may not contain a ';', and the
 * connection is put in read-only mode before it runs. Anything else exits 3
 * without touching the database. Both accounts this is pointed at are
 * read-only anyway; this is the belt to that braces.
 *
 * OUTPUT PROTOCOL (one record per line, TAB separated, machine-read by
 * lib/Harness.Common.ps1 ConvertFrom-DbQueryOutput):
 *   COLS<TAB>name1<TAB>name2...       column labels, always first
 *   ROW<TAB>v1<TAB>v2...              one per row
 *   TRUNCATED<TAB><max>               only when the row cap was hit
 *   END<TAB><rowcount>                always last - its absence means the
 *                                     output was torn and must not be trusted
 * Values are escaped so a TAB, CR, LF or backslash inside data survives:
 * '\' -> '\\', TAB -> '\t', CR -> '\r', LF -> '\n'. SQL NULL prints as '\N'.
 * Nothing is trimmed - whitespace in a value is data here too.
 *
 * Exit codes: 0 ran, 2 failed (message on stderr, verbatim), 3 refused as
 * not read-only.
 *
 * SERVER MODE (2026-09-14): DbQuery <jdbcUrl> <user> --serve
 * One JVM, one connection, many statements. A status push against the TMS
 * load database needs several reads per test case (load id, status before,
 * status polls after each call, carrier) and the first full matrix spent
 * ~2 s of JVM start-up and source compilation on EVERY one of ~700 reads -
 * 25 minutes of a 105-minute run. In server mode the harness keeps this
 * process alive for the run and talks to it over stdin/stdout:
 *   password line first (as always), then one request per line
 *     Q<TAB>sql<TAB>bind1<TAB>bind2...      (same escaping as the output)
 *     QUIT                                  (or EOF) ends the process, exit 0
 *   and one reply per request, the same protocol as a one-shot run
 *     COLS / ROW... / [TRUNCATED] / END<TAB>n      on success
 *     ERR<TAB>message                              on failure - the JVM
 *                                                  stays up for the next one
 * The read-only guard applies to every request. A connection the driver
 * reports as no longer valid is reopened before the next query; if that
 * fails the request answers ERR and the harness falls back to one-shot
 * runs. The process also exits when its stdin closes, so a harness that
 * dies takes its server with it.
 *
 * HARD CONSTRAINTS - do not modernise this file:
 *  - Java 6 source (class file major version 50 when built by
 *    java/Build-Embed.ps1 with JDK 8): NO generics, diamond,
 *    try-with-resources, multi-catch, lambdas or java.nio.file.
 *  - Uses ONLY java.sql, so the Oracle driver is needed at RUN time only.
 *  - It is also runnable UNCOMPILED: SQL Developer's bundled Java 17 runtime
 *    carries the jdk.compiler module, so `java -cp ojdbc11.jar DbQuery.java
 *    ...` source-launches it. That is how the AVD, which has no javac, runs
 *    it. The harness prefers java/classes/DbQuery.class when one is
 *    installed and falls back to the source file otherwise.
 */
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;

public class DbQuery {

    private static final int MAX_ROWS = 5000;

    public static void main(String[] args) {
        int rc = 0;
        Connection conn = null;
        try {
            if (args.length < 3) {
                System.err.println("usage: DbQuery <jdbcUrl> <user> <sql> [<bind> ...]  (password on stdin)");
                System.exit(2);
            }
            String url = args[0];
            String user = args[1];
            String sql = args[2];

            if ("--serve".equals(sql)) {
                System.exit(serve(url, user));
            }

            if (!isReadOnlySql(sql)) {
                System.err.println("DbQuery REFUSED: only a single SELECT (or WITH ... SELECT) is allowed, "
                        + "with no ';'. This tool is read-only by contract.");
                System.exit(3);
            }

            // UTF-8 explicitly on both streams: the PowerShell side pipes the
            // password as preamble-free UTF-8 and reads stdout as UTF-8, so
            // both ends agree regardless of the platform default charset.
            BufferedReader r = new BufferedReader(new InputStreamReader(System.in, "UTF-8"));
            String password = r.readLine();
            if (password == null) {
                password = "";
            }
            PrintStream out = new PrintStream(System.out, true, "UTF-8");

            // Older ojdbc needs the explicit registration; ojdbc8+ self-registers.
            try {
                Class.forName("oracle.jdbc.OracleDriver");
            } catch (Throwable ignore) {
            }

            conn = DriverManager.getConnection(url, user, password);
            try {
                conn.setReadOnly(true);
            } catch (Throwable ignore) {
                // Some drivers reject it; the SQL guard above still holds.
            }

            String[] binds = new String[args.length - 3];
            for (int i = 3; i < args.length; i++) {
                binds[i - 3] = args[i];
            }
            runQuery(conn, sql, binds, out);
        } catch (Throwable t) {
            System.err.println("DbQuery FAILED: " + t.toString());
            rc = 2;
        } finally {
            if (conn != null) {
                try {
                    conn.close();
                } catch (Throwable ignore) {
                }
            }
        }
        System.exit(rc);
    }

    /** One statement -> COLS / ROW... / [TRUNCATED] / END on out. Throws on failure. */
    static void runQuery(Connection conn, String sql, String[] binds, PrintStream out) throws Exception {
        PreparedStatement ps = conn.prepareStatement(sql);
        try {
            for (int i = 0; i < binds.length; i++) {
                ps.setString(i + 1, binds[i]);
            }
            ps.setMaxRows(MAX_ROWS + 1);
            ResultSet rs = ps.executeQuery();
            try {
                ResultSetMetaData md = rs.getMetaData();
                int n = md.getColumnCount();
                StringBuffer head = new StringBuffer("COLS");
                for (int c = 1; c <= n; c++) {
                    head.append('\t').append(escape(md.getColumnLabel(c)));
                }
                out.println(head.toString());

                int rows = 0;
                boolean truncated = false;
                while (rs.next()) {
                    if (rows >= MAX_ROWS) {
                        truncated = true;
                        break;
                    }
                    StringBuffer line = new StringBuffer("ROW");
                    for (int c = 1; c <= n; c++) {
                        String v = rs.getString(c);
                        line.append('\t');
                        if (v == null) {
                            line.append("\\N");
                        } else {
                            line.append(escape(v));
                        }
                    }
                    out.println(line.toString());
                    rows++;
                }
                if (truncated) {
                    out.println("TRUNCATED\t" + MAX_ROWS);
                }
                out.println("END\t" + rows);
            } finally {
                rs.close();
            }
        } finally {
            ps.close();
        }
    }

    static Connection open(String url, String user, String password) throws Exception {
        Connection c = DriverManager.getConnection(url, user, password);
        try {
            c.setReadOnly(true);
        } catch (Throwable ignore) {
            // Some drivers reject it; the SQL guard still holds.
        }
        return c;
    }

    /**
     * Server mode: password on the first stdin line, then one request per
     * line until QUIT or EOF. Every reply ends with END or ERR, so the reader
     * on the other side always knows where a reply stops.
     */
    static int serve(String url, String user) {
        Connection conn = null;
        try {
            BufferedReader r = new BufferedReader(new InputStreamReader(System.in, "UTF-8"));
            String password = r.readLine();
            if (password == null) {
                password = "";
            }
            PrintStream out = new PrintStream(System.out, true, "UTF-8");
            try {
                Class.forName("oracle.jdbc.OracleDriver");
            } catch (Throwable ignore) {
            }
            conn = open(url, user, password);
            out.println("READY");
            while (true) {
                String line = r.readLine();
                if (line == null || "QUIT".equals(line)) {
                    break;
                }
                if (line.length() == 0) {
                    continue;
                }
                if (!line.startsWith("Q\t")) {
                    out.println("ERR\t" + escape("DbQuery: unknown request (expected Q<TAB>sql<TAB>binds...)"));
                    continue;
                }
                String[] parts = splitTabs(line.substring(2));
                String sql = unescape(parts[0]);
                String[] binds = new String[parts.length - 1];
                for (int i = 1; i < parts.length; i++) {
                    binds[i - 1] = unescape(parts[i]);
                }
                if (!isReadOnlySql(sql)) {
                    out.println("ERR\t" + escape("DbQuery REFUSED: only a single SELECT (or WITH ... SELECT) is allowed, "
                            + "with no ';'. This tool is read-only by contract."));
                    continue;
                }
                try {
                    boolean valid = true;
                    try {
                        valid = conn.isValid(3);
                    } catch (Throwable ignore) {
                        valid = false;
                    }
                    if (!valid) {
                        try {
                            conn.close();
                        } catch (Throwable ignore) {
                        }
                        conn = open(url, user, password);
                    }
                    runQuery(conn, sql, binds, out);
                } catch (Throwable t) {
                    out.println("ERR\t" + escape("DbQuery FAILED: " + t.toString()));
                }
            }
            return 0;
        } catch (Throwable t) {
            System.err.println("DbQuery FAILED: " + t.toString());
            return 2;
        } finally {
            if (conn != null) {
                try {
                    conn.close();
                } catch (Throwable ignore) {
                }
            }
        }
    }

    /** Split on TAB keeping empty fields (String.split drops trailing empties). */
    static String[] splitTabs(String s) {
        java.util.ArrayList list = new java.util.ArrayList();
        int start = 0;
        while (true) {
            int i = s.indexOf('\t', start);
            if (i < 0) {
                list.add(s.substring(start));
                break;
            }
            list.add(s.substring(start, i));
            start = i + 1;
        }
        String[] arr = new String[list.size()];
        for (int k = 0; k < arr.length; k++) {
            arr[k] = (String) list.get(k);
        }
        return arr;
    }

    /** Inverse of escape(): \\ \t \r \n. */
    static String unescape(String v) {
        if (v.indexOf('\\') < 0) {
            return v;
        }
        StringBuffer b = new StringBuffer(v.length());
        for (int i = 0; i < v.length(); i++) {
            char ch = v.charAt(i);
            if (ch == '\\' && i + 1 < v.length()) {
                char nx = v.charAt(i + 1);
                if (nx == '\\') {
                    b.append('\\');
                    i++;
                    continue;
                } else if (nx == 't') {
                    b.append('\t');
                    i++;
                    continue;
                } else if (nx == 'r') {
                    b.append('\r');
                    i++;
                    continue;
                } else if (nx == 'n') {
                    b.append('\n');
                    i++;
                    continue;
                }
            }
            b.append(ch);
        }
        return b.toString();
    }

    /** SELECT or WITH after leading whitespace and comments; no ';' anywhere. */
    static boolean isReadOnlySql(String sql) {
        if (sql == null) {
            return false;
        }
        if (sql.indexOf(';') >= 0) {
            return false;
        }
        String s = sql;
        // Strip leading whitespace, -- line comments and /* block comments */.
        while (true) {
            s = s.trim();
            if (s.startsWith("--")) {
                int nl = s.indexOf('\n');
                if (nl < 0) {
                    return false;
                }
                s = s.substring(nl + 1);
            } else if (s.startsWith("/*")) {
                int end = s.indexOf("*/");
                if (end < 0) {
                    return false;
                }
                s = s.substring(end + 2);
            } else {
                break;
            }
        }
        String u = s.toUpperCase();
        if (u.startsWith("SELECT")) {
            return u.length() == 6 || !Character.isLetterOrDigit(u.charAt(6));
        }
        if (u.startsWith("WITH")) {
            return u.length() == 4 || !Character.isLetterOrDigit(u.charAt(4));
        }
        return false;
    }

    static String escape(String v) {
        StringBuffer b = new StringBuffer(v.length() + 8);
        for (int i = 0; i < v.length(); i++) {
            char ch = v.charAt(i);
            if (ch == '\\') {
                b.append("\\\\");
            } else if (ch == '\t') {
                b.append("\\t");
            } else if (ch == '\r') {
                b.append("\\r");
            } else if (ch == '\n') {
                b.append("\\n");
            } else {
                b.append(ch);
            }
        }
        return b.toString();
    }
}
