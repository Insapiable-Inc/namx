// Writes every registered parity case (or the ones named after the directory) to
// <directory>/<name>.bin: `reference <directory> [name…]`.

#include <cstdio>
#include <set>
#include <string>

#include "parity.hpp"

int main(int argc, char** argv) {
    if (argc < 2) {
        std::fprintf(stderr, "usage: reference <directory> [case…]\n");
        return 2;
    }
    const std::string directory = argv[1];
    const std::set<std::string> wanted(argv + 2, argv + argc);
    int written = 0;
    for (const parity::Case* c : parity::registry()) {
        if (!wanted.empty() && !wanted.contains(c->name)) {
            continue;
        }
        const std::string path = directory + "/" + c->name + ".bin";
        FILE* file = std::fopen(path.c_str(), "wb");
        if (!file) {
            std::fprintf(stderr, "cannot write %s\n", path.c_str());
            return 1;
        }
        c->write(file);
        if (std::fclose(file) != 0) {
            return 1;
        }
        ++written;
    }
    std::printf("%d reference case(s) written\n", written);
    return written > 0 ? 0 : 1;
}
