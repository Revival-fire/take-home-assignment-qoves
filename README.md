
# QOVES Take-Home Assignment

This repository contains my solution to the **QOVES Inc. Senior DevOps Engineering Take-Home Assignment**.

The objective of this project was to design and implement a Kubernetes deployment for the QOVES API while demonstrating sound engineering judgment, GitOps best practices, secure secret management, network isolation, observability, and operational readiness.

The solution was intentionally designed to prioritize **maintainability, security, and reproducibility** over unnecessary complexity. Rather than focusing solely on deploying a working application, the implementation demonstrates the reasoning behind key architectural decisions, including the choice of networking, GitOps workflow, secret management strategy, storage configuration, and monitoring approach.

Key technologies used in this solution include:

* **Kubernetes** for container orchestration
* **Argo CD** for GitOps-based continuous reconciliation
* **Calico** for Kubernetes NetworkPolicy enforcement
* **Sealed Secrets** for secure GitOps-compatible secret management
* **NGINX Ingress Controller** for external application access
* **Prometheus** for application monitoring and health visibility
* **PostgreSQL** deployed as a StatefulSet with persistent storage

This document explains how the solution can be deployed from scratch, the overall repository structure, the GitOps workflow, the architectural decisions made during implementation, and the trade-offs considered throughout the project. It also demonstrates how the implementation satisfies the assignment requirements while following Kubernetes and cloud-native best practices.
