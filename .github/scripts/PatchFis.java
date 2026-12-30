import org.objectweb.asm.*;

import java.io.*;
import java.util.zip.*;

/**
 * 把 firebase-installations 里的 getFingerprintHashForPackage() 替换为直接返回官方证书指纹。
 *
 * 背景：Telegram 用仓库自带的 dummy keystore 签名，与官方证书不同，
 *       Firebase Installations 会校验 X-Android-Cert → 403 → FCM 注册失败。
 *
 * 用法：java -cp .:asm.jar PatchFis <classes.jar>
 *       原地改写 classes.jar（只动一个类的一个方法，其余 39 个类字节不变）
 */
public class PatchFis {

    static final String TARGET =
            "com/google/firebase/installations/remote/FirebaseInstallationServiceClient.class";

    // 官方 APK 签名证书 SHA-1（CN=Nikolay Kudashov, O=VK）
    static final String FP = "9723E5838612E9C7C08CA2C6573B6026D7A51F8F";

    public static void main(String[] args) throws Exception {
        if (args.length != 1) {
            System.err.println("usage: PatchFis <classes.jar>");
            System.exit(2);
        }
        File jar = new File(args[0]);

        // 预扫描：目标不存在就直接失败，绝不碰原文件
        boolean found = false;
        try (ZipInputStream z = new ZipInputStream(new FileInputStream(jar))) {
            ZipEntry e;
            while ((e = z.getNextEntry()) != null) {
                if (e.getName().equals(TARGET)) { found = true; break; }
            }
        }
        if (!found) {
            System.err.println("::error::补丁目标不存在: " + TARGET);
            System.exit(1);
        }

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (ZipInputStream zin = new ZipInputStream(new FileInputStream(jar));
             ZipOutputStream zout = new ZipOutputStream(out)) {
            ZipEntry e;
            while ((e = zin.getNextEntry()) != null) {
                byte[] d = zin.readAllBytes();
                if (e.getName().equals(TARGET)) d = patch(d);
                zout.putNextEntry(new ZipEntry(e.getName()));
                zout.write(d);
                zout.closeEntry();
            }
        }
        try (FileOutputStream fos = new FileOutputStream(jar)) {
            fos.write(out.toByteArray());
        }
        System.out.println("patched: " + TARGET);
    }

    static byte[] patch(byte[] d) {
        ClassReader cr = new ClassReader(d);
        // 不传 cr：SymbolTable 从空开始，只保留新字节码实际用到的常量，
        // 原方法里那些死常量（PackageManager/StringBuilder/Hex 等）全部丢弃（实测小 1.6KB）
        ClassWriter cw = new ClassWriter(ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int acc, String n, String desc, String sig, String[] ex) {
                // 丢弃原方法，visitEnd 里重建
                return n.equals("getFingerprintHashForPackage") ? null
                        : super.visitMethod(acc, n, desc, sig, ex);
            }

            @Override
            public void visitEnd() {
                MethodVisitor mv = super.visitMethod(Opcodes.ACC_PRIVATE,
                        "getFingerprintHashForPackage", "()Ljava/lang/String;", null, null);
                mv.visitCode();
                mv.visitLdcInsn(FP);
                mv.visitInsn(Opcodes.ARETURN);
                mv.visitMaxs(1, 1);
                mv.visitEnd();
                super.visitEnd();
            }
        }, ClassReader.SKIP_DEBUG);
        return cw.toByteArray();
    }
}
