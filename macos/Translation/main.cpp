// Optional, offline, one-language-pair translator. Its only inputs are a
// bundled model directory and short, single-line recognition results on stdin.
// The app keeps one request in flight and discards superseded drafts.
#include <algorithm>
#include <iostream>
#include <string>
#include <vector>
#include <ctranslate2/translator.h>
#include <sentencepiece_processor.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    try {
        const std::string root(argv[1]);
        sentencepiece::SentencePieceProcessor tokenizer;
        if (!tokenizer.Load(root + "/sentencepiece.model").ok()) return 3;
        ctranslate2::ReplicaPoolConfig pool;
        pool.num_threads_per_replica = 2;
        ctranslate2::Translator translator(root + "/model", ctranslate2::Device::CPU,
                                            ctranslate2::ComputeType::AUTO, {0}, false, pool);
        ctranslate2::TranslationOptions options;
        options.max_input_length = 192;
        std::string line;
        std::cout << "ready\n" << std::flush;
        while (std::getline(std::cin, line)) {
            if (line.empty() || line.size() > 4096) return 4;
            // A draft is allowed to change only the part that hasn't been
            // displayed. Decode the rest using the confirmed translation as
            // context, so word order and inflections can depend on it.
            std::string prefix;
            options.beam_size = 3;
            if (line.size() > 2 && line[1] == '\t') {
                if (line[0] != 'D' && line[0] != 'F') return 4;
                const auto split = line.find('\t', 2);
                if (split == std::string::npos) return 4;
                prefix = line.substr(2, split - 2);
                // Fast, revisable previews. Preserve the wider search for
                // complete sentences, including the committed prefix.
                options.beam_size = line[0] == 'F' ? 3 : 1;
                line.erase(0, split + 1);
            }
            std::vector<std::string> tokens, confirmed;
            if (!tokenizer.Encode(line, &tokens).ok() || tokens.empty()) return 5;
            if (!prefix.empty() && !tokenizer.Encode(prefix, &confirmed).ok()) return 5;
            options.max_decoding_length = std::min<size_t>(240, std::max(tokens.size() * 2 + 12, confirmed.size() + 16));
            auto result = translator.translate_batch({tokens}, {confirmed}, options);
            std::string text;
            if (result.size() != 1 || !tokenizer.Decode(result.front().output(), &text).ok()) return 6;
            for (auto &ch : text) if (static_cast<unsigned char>(ch) < 32) ch = ' ';
            std::cout << text << '\n' << std::flush;
        }
    } catch (const std::exception &) {
        // Do not leak media text in logs.
        return 7;
    }
}
