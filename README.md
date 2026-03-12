GoIP SMS Receiver & Web Dashboard

A complete, one-step automated installation script for a custom GoIP SMS receiving server. This project sets up a lightweight UDP backend to catch and parse incoming SMS messages from GoIP GSM hardware gateways, alongside a responsive Flask web interface to read those messages and manage user access.

The entire stack is deployed automatically, including Python virtual environments, database initialization, and systemd services for continuous operation.
Key Features

    Automated Deployment: A single bash script handles system dependencies, creates an isolated Python environment, initializes the SQLite database, and creates standard systemd services (goip-udp and goip-web).

    Custom UDP Backend: Listens for GoIP proprietary network packets, handles keepalives, parses sender IDs and SIM slot numbers, and features built-in 20-second deduplication to prevent spamming from network retries.

    Responsive Web Dashboard: Built with Flask and Bootstrap, providing a clean UI with auto-refresh to monitor incoming text messages in real-time.

    Role-Based Access Control: Features an admin panel to create standard or restricted users.

    Hardware Isolation: You can restrict specific users so they can only view messages arriving on a specific SIM Line (e.g., Line 2) or from a specific GoIP Device IP.

System Requirements & Compatibility

This stack is built to be extremely lightweight and has been successfully tested in the following environment:

    Virtualization: Proxmox VE

    Environment: LXC (Linux Containers)

    Operating System: Debian 12 and Debian 13

It requires root privileges to install system packages, create the virtual environment, and configure the systemd services.
Usage

Run the following command as root on a fresh Debian 12 or 13 container:
    Bash

    bash install_goip.sh

The script will automatically clean up any previous installations in /opt/goip-server and build the new environment from scratch.
Default Access

Once the script finishes, the services will start automatically.

    Web UI: http://<your-server-ip>:5000

    Default Username: admin

    Default Password: admin123

GoIP Hardware Configuration

To route your incoming SMS messages to this server, log into your GoIP device's web interface, navigate to the SMS routing settings, and configure the following parameters:

    SMS Server: Enable

    Server IP: The IP address of the machine running this script

    Port: 44444 (Default UDP port)

    ID: admin

    Password: admin

Architecture

    Backend: Python socket library handling UDP traffic.

    Frontend: Python Flask, SQLAlchemy, Flask-Login, and Gunicorn.

    Database: SQLite3 (sms.db).