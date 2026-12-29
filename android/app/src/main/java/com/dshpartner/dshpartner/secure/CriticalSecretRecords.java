package com.dshpartner.dshpartner.secure;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/**
 * Critical encrypted settings: readers never see bytes before successful
 * durable staging and an atomic publish. No SharedPreferences cache is used.
 */
public final class CriticalSecretRecords {
    private static final Object LOCK = new Object();
    private static final int MAX_BYTES = 2 * 1024 * 1024;

    @FunctionalInterface
    interface StageWriter {
        void write(File staging, byte[] bytes) throws IOException;
    }

    @FunctionalInterface
    interface Publisher {
        void publish(File staging, File target) throws IOException;
    }

    private final File directory;
    private final StageWriter stageWriter;
    private final Publisher publisher;

    public CriticalSecretRecords(File directory) {
        this(directory, (staging, bytes) -> {
            try (FileOutputStream out = new FileOutputStream(staging)) {
                out.write(bytes);
                out.getFD().sync();
            }
        }, (staging, target) -> Files.move(staging.toPath(), target.toPath(),
            StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING));
    }

    // Only for unit tests that simulate disk-write and atomic-move failures.
    CriticalSecretRecords(File directory, StageWriter stageWriter, Publisher publisher) {
        this.directory = directory;
        this.stageWriter = stageWriter;
        this.publisher = publisher;
    }

    private File entry(String key) throws IOException {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256")
                .digest(key.getBytes(StandardCharsets.UTF_8));
            char[] hex = new char[digest.length * 2];
            String alphabet = "0123456789abcdef";
            for(int i=0; i<digest.length; ++i) {
                hex[i*2]=alphabet.charAt((digest[i] & 0xff) >>> 4);
                hex[i*2+1]=alphabet.charAt(digest[i] & 15);
            }
            return new File(directory, new String(hex));
        } catch(NoSuchAlgorithmException cause) {
            throw new IOException("hash-unavailable", cause);
        }
    }

    public String read(String key) throws IOException {
        synchronized(LOCK) {
            File target = entry(key);
            if (!target.exists()) return null;
            if (!target.isFile() || target.length() <= 0 || target.length() > MAX_BYTES) {
                throw new IOException("record-unavailable");
            }
            return new String(Files.readAllBytes(target.toPath()), StandardCharsets.UTF_8);
        }
    }

    public void put(String key, String encryptedValue) throws IOException {
        byte[] bytes = encryptedValue.getBytes(StandardCharsets.UTF_8);
        if (bytes.length == 0 || bytes.length > MAX_BYTES) {
            throw new IOException("record-size-rejected");
        }
        synchronized(LOCK) {
            if (!directory.isDirectory() && !directory.mkdirs() && !directory.isDirectory()) {
                throw new IOException("private-directory-unavailable");
            }
            File target = entry(key);
            File staging = File.createTempFile("secure-", ".staging", directory);
            try {
                stageWriter.write(staging, bytes);
                publisher.publish(staging, target);
                // Publishing is the final fallible commit operation. Failure
                // during cleanup cannot turn a successful move into rollback.
            } finally {
                try { Files.deleteIfExists(staging.toPath()); }
                catch(IOException ignored) { /* orphaned ciphertext is unreadable as active */ }
            }
        }
    }

    public void delete(String key) throws IOException {
        synchronized(LOCK) {
            Files.deleteIfExists(entry(key).toPath());
        }
    }
}
