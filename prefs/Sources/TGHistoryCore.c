//
//  TGHistoryCore.c (shim) —— 让设置面板 bundle 复用 tweak 侧同一份纯 C 实现
//
//  为什么要有这个文件：
//    prefs/ 是 theos 的 subproject，构建时工作目录在 prefs/ 里。
//    如果在 Makefile 里直接写 ../src/TGHistoryCore.c，目标文件路径会跑出
//    obj 目录（变成 _theos/../../src/...），theos 的 mkdir -p 会失败。
//    用同目录下的一个 shim 去 #include 真实文件，对象就落在 prefs 自己的
//    obj 目录里，行为等价且构建路径干净。
//
//  被 #include 的文件里已经包含了它自己的头文件，所以这里不需要再引一次。
//
#include "../../src/TGHistoryCore.c"
