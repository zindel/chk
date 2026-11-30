"""Phase 1: character-level diacritics tagger (stage A of the plan)."""

from chk import memguard

memguard.configure_mps()  # PYTORCH_MPS_HIGH_WATERMARK_RATIO must be set before torch is imported
