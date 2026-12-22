#include <windows.h>
#include <iostream>

int main() {
    const UINT old_cp = GetConsoleOutputCP();
    if (old_cp) SetConsoleOutputCP(CP_UTF8);

    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD old_mode = 0;
    const bool console = GetConsoleMode(output, &old_mode);
    if (console) {
        SetConsoleMode(output, old_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    }

    std::cout << "\033[32mXin chào Việt Nam!\033[0m\n"
              << "Nhập hai số nguyên, ví dụ 12 30: ";
    int a, b;
    const bool ok = bool(std::cin >> a >> b);
    if (ok) {
        std::cout << "\033[36mTổng = " << static_cast<long long>(a) + b
                  << "\033[0m\n";
    } else {
        std::cout << "\033[31mDữ liệu không hợp lệ.\033[0m\n";
    }

    std::cout.flush();
    if (console) SetConsoleMode(output, old_mode);
    if (old_cp) SetConsoleOutputCP(old_cp);
    return ok ? 0 : 1;
}
