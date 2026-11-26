#ifndef RUNNER_PRIVATE_STORAGE_H_
#define RUNNER_PRIVATE_STORAGE_H_

#include <flutter/binary_messenger.h>

#include <memory>

// Owns the method channel and its exclusive TDLib session leases.
class PrivateStorage {
 public:
  explicit PrivateStorage(flutter::BinaryMessenger* messenger);
  ~PrivateStorage();

  PrivateStorage(const PrivateStorage&) = delete;
  PrivateStorage& operator=(const PrivateStorage&) = delete;

 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_PRIVATE_STORAGE_H_
