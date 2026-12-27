package com.zhangaccounting.tally_llm;

import androidx.core.content.FileProvider;

/**
 * Isolated {@link FileProvider} subclass for temporary camera capture files
 * used by offline receipt OCR, avoiding manifest merger collisions with other
 * plugins declaring {@code androidx.core.content.FileProvider}.
 */
public final class TallyOcrFileProvider extends FileProvider {}
