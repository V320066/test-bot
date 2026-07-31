/*
 * MqPut.java - one message, one put, byte-exact.
 *
 * Usage: MqPut <qmgr> <host> <port> <channel> <ccsid> <user|-> <queue> <payloadFile>
 * Prints "OK <messageIdHex>" on success and exits 0; prints the error to
 * stderr and exits non-zero otherwise.
 *
 * HARD CONSTRAINTS - do not modernise this file:
 *  - Compiled for the MQ Explorer JRE (IBM J9, Java 1.6.0): class file major
 *    version 50. NO generics, diamond, try-with-resources, multi-catch,
 *    lambdas or java.nio.file - Java 6 cannot express them. Compile with
 *    JDK 8:  javac -source 1.6 -target 1.6 MqPut.java
 *  - Every com.ibm.mq class is loaded by REFLECTION so this compiles with no
 *    MQ jars present (it is built off-machine; the AVD has no compiler).
 *  - The payload is read as raw bytes and written with MQMessage.write(byte[])
 *    - never writeString - so the bytes on the queue are exactly the bytes of
 *    the file. The file is UTF-8 (no BOM) and characterSet is set to the
 *    configured CCSID (1208), format MQSTR, no RFH2 header.
 *  - At runtime the classpath must include connector.jar from the
 *    directory-form plugin com.ibm.mq.runtime.thirdparty_7.5.0... under lib -
 *    com.ibm.mq references javax.resource and dies with NoClassDefFoundError
 *    without it. The PowerShell side builds the classpath by matching jar
 *    PATHS against 'com.ibm.mq' for exactly that reason.
 */
import java.io.File;
import java.io.FileInputStream;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;

public class MqPut {

    // MQOO_OUTPUT = 16, MQOO_FAIL_IF_QUIESCING = 8192
    private static final int OPEN_OPTIONS = 16 + 8192;

    public static void main(String[] args) {
        try {
            if (args.length < 8) {
                System.err.println("usage: MqPut <qmgr> <host> <port> <channel> <ccsid> <user|-> <queue> <payloadFile>");
                System.exit(2);
            }
            String qmgrName = args[0];
            String host = args[1];
            int port = Integer.parseInt(args[2]);
            String channel = args[3];
            int ccsid = Integer.parseInt(args[4]);
            String user = args[5];
            String queueName = args[6];
            String path = args[7];

            byte[] payload = readFile(path);

            Class envCls = Class.forName("com.ibm.mq.MQEnvironment");
            envCls.getField("hostname").set(null, host);
            envCls.getField("port").setInt(null, port);
            envCls.getField("channel").set(null, channel);
            if (!"-".equals(user)) {
                envCls.getField("userID").set(null, user);
                envCls.getField("password").set(null, "");
            }

            Class qmCls = Class.forName("com.ibm.mq.MQQueueManager");
            Object qmgr = qmCls.getConstructor(new Class[] { String.class })
                               .newInstance(new Object[] { qmgrName });

            Method access = qmCls.getMethod("accessQueue",
                    new Class[] { String.class, Integer.TYPE });
            Object queue = access.invoke(qmgr,
                    new Object[] { queueName, new Integer(OPEN_OPTIONS) });

            Class msgCls = Class.forName("com.ibm.mq.MQMessage");
            Object msg = msgCls.newInstance();
            msgCls.getField("characterSet").setInt(msg, ccsid);
            msgCls.getField("format").set(msg, "MQSTR   ");   // MQFMT_STRING, 8 chars
            Method write = msgCls.getMethod("write", new Class[] { byte[].class });
            write.invoke(msg, new Object[] { payload });

            Class pmoCls = Class.forName("com.ibm.mq.MQPutMessageOptions");
            Object pmo = pmoCls.newInstance();

            Method put = queue.getClass().getMethod("put", new Class[] { msgCls, pmoCls });
            put.invoke(queue, new Object[] { msg, pmo });

            byte[] msgId = (byte[]) msgCls.getField("messageId").get(msg);

            Method closeQ = queue.getClass().getMethod("close", new Class[0]);
            closeQ.invoke(queue, new Object[0]);
            Method disc = qmCls.getMethod("disconnect", new Class[0]);
            disc.invoke(qmgr, new Object[0]);

            System.out.println("OK " + toHex(msgId));
            System.exit(0);
        } catch (Throwable t) {
            Throwable real = t;
            if (t instanceof InvocationTargetException) {
                Throwable target = ((InvocationTargetException) t).getTargetException();
                if (target != null) {
                    real = target;
                }
            }
            System.err.println("MqPut FAILED: " + real.toString());
            if (real instanceof NoClassDefFoundError) {
                System.err.println("hint: is connector.jar (com.ibm.mq.runtime.thirdparty plugin, lib/) on the classpath? The classpath rule must match jar PATHS containing com.ibm.mq, not filenames.");
            }
            System.exit(2);
        }
    }

    private static byte[] readFile(String path) throws Exception {
        File f = new File(path);
        long len = f.length();
        if (len <= 0) {
            throw new Exception("payload file is empty or missing: " + path);
        }
        byte[] buf = new byte[(int) len];
        FileInputStream in = new FileInputStream(f);
        try {
            int off = 0;
            while (off < buf.length) {
                int n = in.read(buf, off, buf.length - off);
                if (n < 0) {
                    throw new Exception("unexpected EOF reading " + path);
                }
                off += n;
            }
        } finally {
            in.close();
        }
        return buf;
    }

    private static String toHex(byte[] bytes) {
        if (bytes == null) {
            return "";
        }
        StringBuffer sb = new StringBuffer();
        for (int i = 0; i < bytes.length; i++) {
            String h = Integer.toHexString(bytes[i] & 0xff);
            if (h.length() == 1) {
                sb.append('0');
            }
            sb.append(h);
        }
        return sb.toString();
    }
}
