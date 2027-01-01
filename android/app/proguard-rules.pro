# 只裁剪未使用的第三方依赖死代码，不混淆类名与方法名（零反射改名风险、堆栈可读）
-dontobfuscate
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod,SourceFile,LineNumberTable

# 100% 完整保留本项目自身所有类、字段、方法与 WebView @JavascriptInterface 桥接
-keep class com.antunes.app.** { *; }
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}

# 显式保留 Media3 音频解封装器（配合 Media3 自带 consumer rules 双重兜底）
-keep class androidx.media3.extractor.flac.** { *; }
-keep class androidx.media3.extractor.mp3.** { *; }
-keep class androidx.media3.extractor.mp4.** { *; }
-keep class androidx.media3.extractor.ogg.** { *; }
-keep class androidx.media3.extractor.wav.** { *; }

# 显式保留 Lyricon 状态栏歌词 Provider SDK
-keep class io.github.proify.lyricon.** { *; }

# 忽略编译期注解缺失告警
-dontwarn androidx.annotation.**
-dontwarn com.google.errorprone.annotations.**
-dontwarn org.checkerframework.**
