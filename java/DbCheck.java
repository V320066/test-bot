/*
 * DbCheck.java - is each shipment id in the database?
 *
 * Usage: DbCheck <jdbcUrl> <user> <table> <column> <id> [<id> ...]
 * The password is read from STDIN (first line) so it never appears on a
 * command line. Prints one line per id: "FOUND   <id>" or "MISSING <id>".
 * Exits 0 on success (regardless of found/missing), non-zero on error.
 *
 * HARD CONSTRAINTS - do not modernise this file:
 *  - Java 6 source (class file major version 50): NO generics, diamond,
 *    try-with-resources, multi-catch, lambdas or java.nio.file. Compile with
 *    JDK 8:  javac -source 1.6 -target 1.6 DbCheck.java
 *  - Uses ONLY java.sql, so the Oracle driver is needed at RUN time only
 *    (ojdbc*.jar from SQL Developer goes on the classpath; if it is ojdbc8+
 *    run this under SQL Developer's own Java 8+ JRE).
 *  - Oracle caps IN lists at 1000 expressions - queries chunk at 900.
 */
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.util.HashSet;

public class DbCheck {

    private static final int CHUNK = 900;

    public static void main(String[] args) {
        int rc = 0;
        Connection conn = null;
        try {
            if (args.length < 5) {
                System.err.println("usage: DbCheck <jdbcUrl> <user> <table> <column> <id> [<id> ...]  (password on stdin)");
                System.exit(2);
            }
            String url = args[0];
            String user = args[1];
            String table = args[2];
            String column = args[3];

            // UTF-8 explicitly: the PowerShell side sets $OutputEncoding to
            // UTF-8 when piping the password, so both ends agree regardless
            // of the platform default charset.
            BufferedReader r = new BufferedReader(new InputStreamReader(System.in, "UTF-8"));
            String password = r.readLine();
            if (password == null) {
                password = "";
            }

            // Older ojdbc needs the explicit registration; ojdbc8+ self-registers.
            try {
                Class.forName("oracle.jdbc.OracleDriver");
            } catch (Throwable ignore) {
            }

            conn = DriverManager.getConnection(url, user, password);

            HashSet found = new HashSet();
            for (int start = 4; start < args.length; start += CHUNK) {
                int end = start + CHUNK;
                if (end > args.length) {
                    end = args.length;
                }
                StringBuffer sql = new StringBuffer();
                sql.append("SELECT ").append(column).append(" FROM ").append(table)
                   .append(" WHERE ").append(column).append(" IN (");
                for (int i = start; i < end; i++) {
                    if (i > start) {
                        sql.append(',');
                    }
                    sql.append('?');
                }
                sql.append(')');

                PreparedStatement ps = conn.prepareStatement(sql.toString());
                try {
                    for (int i = start; i < end; i++) {
                        ps.setString(i - start + 1, args[i]);
                    }
                    ResultSet rs = ps.executeQuery();
                    try {
                        while (rs.next()) {
                            String v = rs.getString(1);
                            if (v != null) {
                                found.add(v.trim());
                            }
                        }
                    } finally {
                        rs.close();
                    }
                } finally {
                    ps.close();
                }
            }

            for (int i = 4; i < args.length; i++) {
                if (found.contains(args[i])) {
                    System.out.println("FOUND   " + args[i]);
                } else {
                    System.out.println("MISSING " + args[i]);
                }
            }
        } catch (Throwable t) {
            System.err.println("DbCheck FAILED: " + t.toString());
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
}
