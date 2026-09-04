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

            PreparedStatement ps = conn.prepareStatement(sql);
            try {
                for (int i = 3; i < args.length; i++) {
                    ps.setString(i - 2, args[i]);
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
