package dev.remotecl.remote_cl

import androidx.core.content.FileProvider

// A class of its own: plugins declare FileProviders too, and the manifest
// takes each class once.
class UpdateFileProvider : FileProvider()
