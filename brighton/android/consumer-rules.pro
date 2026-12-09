-keepclasseswithmembernames class dev.brighton.BrightonNative {
    native <methods>;
}
-keep class dev.brighton.BrightonThreadPerformance {
    static dev.brighton.BrightonThreadPerformance begin(int, long);
    void work(long, long);
    void pause();
    void finish();
}
