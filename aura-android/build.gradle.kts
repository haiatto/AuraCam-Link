// AGP 9 は Kotlin を内蔵しているので org.jetbrains.kotlin.android は不要。
// Compose コンパイラプラグインを宣言すると KGP のバージョンもこれに揃う。
plugins {
    id("com.android.application") version "9.5.3" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.4.21" apply false
}
