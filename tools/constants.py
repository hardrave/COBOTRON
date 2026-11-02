"""Architecture_Constants of Llama 3.2 1B Instruct.

This is the only module under `tools/` that holds these numbers (Requirement 6
criterion 7). The values come from `.kiro/steering/tech.md`; the Config_Checker
(`tools/check_config.py`) confirms them against the Checkpoint's `config.json`,
`tokenizer.json` and `generation_config.json`. Every other module imports them from here.
"""

from __future__ import annotations

HIDDEN_SIZE = 2048
NUM_LAYERS = 16
NUM_HEADS = 32
NUM_KV_HEADS = 8
HEAD_DIM = 64
INTERMEDIATE_SIZE = 8192
VOCAB_SIZE = 128256
REGULAR_TOKENS = 128000

RMS_NORM_EPS = 1e-5
ROPE_THETA = 500000.0
ROPE_TYPE = "llama3"
ROPE_FACTOR = 32.0
ROPE_LOW_FREQ_FACTOR = 1.0
ROPE_HIGH_FREQ_FACTOR = 4.0
ROPE_ORIGINAL_MAX_POS = 8192
TIE_WORD_EMBEDDINGS = True
HIDDEN_ACT = "silu"

BOS_ID = 128000
EOS_ID = 128001
START_HEADER_ID = 128006
END_HEADER_ID = 128007
EOM_ID = 128008  # <|eom_id|>
EOT_ID = 128009

# Stop ids for generation, exactly as generation_config.json lists them. The
# mirror's config.json has only 128009, so the stop set comes from here.
GENERATION_EOS_IDS = (EOS_ID, EOM_ID, EOT_ID)

SPECIAL_TEXTS = {
    BOS_ID: "<|begin_of_text|>",
    EOS_ID: "<|end_of_text|>",
    START_HEADER_ID: "<|start_header_id|>",
    END_HEADER_ID: "<|end_header_id|>",
    EOT_ID: "<|eot_id|>",
}

# (constant name, config.json path, expected value). A dotted path names a
# nested field. The special token ids are checked separately by the
# Config_Checker (bos_token_id, config.json eos_token_id contains EOT_ID,
# generation_config.json eos_token_id equals GENERATION_EOS_IDS, tokenizer.json texts).
CHECKS = (
    ("HIDDEN_SIZE", "hidden_size", HIDDEN_SIZE),
    ("NUM_LAYERS", "num_hidden_layers", NUM_LAYERS),
    ("NUM_HEADS", "num_attention_heads", NUM_HEADS),
    ("NUM_KV_HEADS", "num_key_value_heads", NUM_KV_HEADS),
    ("HEAD_DIM", "head_dim", HEAD_DIM),
    ("INTERMEDIATE_SIZE", "intermediate_size", INTERMEDIATE_SIZE),
    ("VOCAB_SIZE", "vocab_size", VOCAB_SIZE),
    ("RMS_NORM_EPS", "rms_norm_eps", RMS_NORM_EPS),
    ("ROPE_THETA", "rope_theta", ROPE_THETA),
    ("ROPE_TYPE", "rope_scaling.rope_type", ROPE_TYPE),
    ("ROPE_FACTOR", "rope_scaling.factor", ROPE_FACTOR),
    ("ROPE_LOW_FREQ_FACTOR", "rope_scaling.low_freq_factor", ROPE_LOW_FREQ_FACTOR),
    ("ROPE_HIGH_FREQ_FACTOR", "rope_scaling.high_freq_factor", ROPE_HIGH_FREQ_FACTOR),
    (
        "ROPE_ORIGINAL_MAX_POS",
        "rope_scaling.original_max_position_embeddings",
        ROPE_ORIGINAL_MAX_POS,
    ),
    ("TIE_WORD_EMBEDDINGS", "tie_word_embeddings", TIE_WORD_EMBEDDINGS),
    ("HIDDEN_ACT", "hidden_act", HIDDEN_ACT),
)
