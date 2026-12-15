package org.andr36oid.storagecare;

import java.io.File;
import java.io.IOException;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.SecureDirectoryStream;
import java.nio.file.attribute.BasicFileAttributeView;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.function.Predicate;

/** Removes individually matched generated files, with no symlink traversal. */
final class GeneratedFiles {
    private GeneratedFiles() { }

    static long remove(File root, File folder, Predicate<String> matches, long before)
            throws IOException {
        if (root == null || !Engine.inside(root, folder)) return 0;
        try (DirectoryStream<Path> stream = Files.newDirectoryStream(root.toPath())) {
            if (!(stream instanceof SecureDirectoryStream<?>)) {
                throw new IOException("secure directory access unavailable");
            }
            return remove((SecureDirectoryStream<Path>) stream,
                    root.toPath().relativize(folder.toPath()), 0, matches, before);
        }
    }

    private static long remove(SecureDirectoryStream<Path> dir, Path folder, int index,
            Predicate<String> matches, long before) throws IOException {
        if (index < folder.getNameCount()) {
            Path component = folder.getName(index);
            if ("..".equals(component.toString())) return 0;
            try {
                if (!attributes(dir, component).isDirectory()) return 0;
                try (SecureDirectoryStream<Path> child = dir.newDirectoryStream(
                        component, LinkOption.NOFOLLOW_LINKS)) {
                    return remove(child, folder, index + 1, matches, before);
                }
            } catch (NoSuchFileException e) {
                return 0;
            }
        }
        long removed = 0;
        for (Path entry : dir) {
            Path name = entry.getFileName();
            if (!matches.test(name.toString())) continue;
            try {
                BasicFileAttributes attr = attributes(dir, name);
                if (attr.isRegularFile() && attr.lastModifiedTime().toMillis() < before) {
                    dir.deleteFile(name);
                    removed += attr.size();
                }
            } catch (NoSuchFileException e) {
                // A concurrent cache eviction already removed this entry.
            }
        }
        return removed;
    }

    private static BasicFileAttributes attributes(SecureDirectoryStream<Path> dir, Path name)
            throws IOException {
        return dir.getFileAttributeView(name, BasicFileAttributeView.class,
                LinkOption.NOFOLLOW_LINKS).readAttributes();
    }
}
