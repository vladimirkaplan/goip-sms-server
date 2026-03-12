#!/bin/bash

# --- CONFIGURATION ---
INSTALL_DIR="/opt/goip-server"
WEB_PORT=5000
UDP_PORT=44444
DB_PATH="$INSTALL_DIR/sms.db"

# 1. PREPARATION & CLEANUP
echo "--- 1. Cleaning up old installs ---"
systemctl stop goip-udp goip-web 2>/dev/null
rm -rf $INSTALL_DIR

# 2. SYSTEM DEPENDENCIES
echo "--- 2. Installing System Dependencies ---"
apt-get update -y
apt-get install -y python3 python3-pip python3-venv sqlite3

# 3. DIRECTORY & VIRTUAL ENV
echo "--- 3. Setting up Python Environment ---"
mkdir -p $INSTALL_DIR/templates
cd $INSTALL_DIR
python3 -m venv venv
source venv/bin/activate
pip install flask flask-sqlalchemy flask-login gunicorn werkzeug

# 4. DATABASE INITIALIZATION (CRITICAL STEP)
# We create the DB *before* starting the app to ensure the Admin user exists.
echo "--- 4. initializing Database & Admin User ---"
python3 - <<EOF
import sqlite3
from werkzeug.security import generate_password_hash
import os

db_file = "$DB_PATH"
if os.path.exists(db_file):
    os.remove(db_file) # Start fresh

conn = sqlite3.connect(db_file)
c = conn.cursor()

# Create Message Table
c.execute('''CREATE TABLE message 
             (id INTEGER PRIMARY KEY, timestamp DATETIME, 
              sender VARCHAR(50), content TEXT, 
              device_ip VARCHAR(50), line_id VARCHAR(10))''')

# Create User Table
c.execute('''CREATE TABLE user 
             (id INTEGER PRIMARY KEY, 
              username VARCHAR(100) UNIQUE, 
              password_hash VARCHAR(200), 
              is_admin BOOLEAN, 
              allowed_ip VARCHAR(50), 
              allowed_line VARCHAR(10))''')

# Create Default Admin
# User: admin, Pass: admin123
p_hash = generate_password_hash("admin123")
c.execute("INSERT INTO user (username, password_hash, is_admin) VALUES (?, ?, ?)", 
          ("admin", p_hash, True))

conn.commit()
conn.close()
print("Database created successfully with Default Admin.")
EOF

# 5. CREATE UDP SERVER (Backend)
# Includes 'srcnum' fix and 'id:TR2' parsing
echo "--- 5. Installing UDP Server (Backend) ---"
cat <<EOF > udp_server.py
import socket
import sqlite3
import datetime
import sys
import re

UDP_IP = "0.0.0.0"
UDP_PORT = $UDP_PORT
DB_PATH = "$DB_PATH"

def log(msg):
    print(f"[{datetime.datetime.now()}] {msg}", flush=True)

def save_to_db(sender, content, device_ip, line_id):
    try:
        conn = sqlite3.connect(DB_PATH)
        c = conn.cursor()
        
        # Deduplication (20s)
        time_limit = datetime.datetime.now() - datetime.timedelta(seconds=20)
        c.execute("SELECT id FROM message WHERE sender=? AND content=? AND timestamp > ?", 
                  (sender, content, time_limit))
        if c.fetchone():
            conn.close()
            log(f"DUPLICATE IGNORED: {sender}")
            return

        c.execute("INSERT INTO message (timestamp, sender, content, device_ip, line_id) VALUES (?, ?, ?, ?, ?)",
                  (datetime.datetime.now(), sender, content, device_ip, line_id))
        conn.commit()
        conn.close()
        log(f"SUCCESS: From {sender} (Line {line_id})")
    except Exception as e:
        log(f"DB ERROR: {e}")

def parse_packet(text):
    data = {}
    clean = text.strip().rstrip(';')
    parts = clean.split(';')
    
    # Handle Header RECEIVE:ID
    if parts[0].startswith('RECEIVE:'):
        try:
            h = parts[0].split(':')
            data['packet_type'] = h[0]
            data['packet_id'] = h[1]
        except: pass

    for p in parts:
        if ':' in p:
            k, v = p.split(':', 1)
            data[k.lower().strip()] = v.strip()
    return data

try:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((UDP_IP, UDP_PORT))
    log(f"LISTENING on UDP {UDP_PORT}")
except Exception as e:
    log(f"BIND ERROR: {e}")
    sys.exit(1)

while True:
    try:
        raw, addr = sock.recvfrom(4096)
        text = raw.decode('utf-8', errors='ignore')
        ip = addr[0]
        pkt = parse_packet(text)

        # 1. Keepalive
        if 'req' in pkt:
            sock.sendto(f"reg:{pkt['req']};status:200".encode(), addr)

        # 2. Incoming SMS
        elif pkt.get('packet_type') == 'RECEIVE':
            msg_id = pkt.get('packet_id')
            
            # SENDER
            sender = "Unknown"
            if 'srcnum' in pkt: sender = pkt['srcnum']
            elif 'src' in pkt: sender = pkt['src']
            elif 'from' in pkt: sender = pkt['from']
            elif 'num' in pkt: sender = pkt['num']

            # CONTENT
            content = pkt.get('msg', '')
            if not content and 'sms' in pkt: content = pkt['sms']

            # LINE ID (Parse TR2 -> 2)
            raw_id = pkt.get('id', '1')
            match = re.search(r'\d+', raw_id)
            sim_slot = match.group() if match else "1"

            save_to_db(sender, content, ip, sim_slot)

            # ACK (Legacy Style for your firmware)
            sock.sendto(f"RECEIVE:{msg_id};OK".encode(), addr)

        # 3. Fallback
        elif text.startswith('RECEIVE:'):
            # Blind fallback
            try:
                msg_id = text.split(';')[0].split(':')[1]
                sock.sendto(f"RECEIVE:{msg_id};OK".encode(), addr)
            except: pass

    except Exception as e:
        log(f"ERROR: {e}")
EOF

# 6. CREATE WEB APP (Frontend)
echo "--- 6. Installing Web App (Frontend) ---"
cat <<EOF > app.py
from flask import Flask, render_template, request, redirect, url_for, flash
from flask_sqlalchemy import SQLAlchemy
from flask_login import LoginManager, UserMixin, login_user, login_required, logout_user, current_user
from werkzeug.security import generate_password_hash, check_password_hash
import datetime

app = Flask(__name__)
app.config['SECRET_KEY'] = 'fresh_install_secret_key'
app.config['SQLALCHEMY_DATABASE_URI'] = 'sqlite:///$DB_PATH'
app.config['SQLALCHEMY_TRACK_MODIFICATIONS'] = False

db = SQLAlchemy(app)
login_manager = LoginManager()
login_manager.init_app(app)
login_manager.login_view = 'login'

class User(UserMixin, db.Model):
    id = db.Column(db.Integer, primary_key=True)
    username = db.Column(db.String(100), unique=True)
    password_hash = db.Column(db.String(200))
    is_admin = db.Column(db.Boolean, default=False)
    allowed_ip = db.Column(db.String(50))
    allowed_line = db.Column(db.String(10))

    def check_password(self, password):
        return check_password_hash(self.password_hash, password)

class Message(db.Model):
    id = db.Column(db.Integer, primary_key=True)
    timestamp = db.Column(db.DateTime, default=datetime.datetime.now)
    sender = db.Column(db.String(50))
    content = db.Column(db.Text)
    device_ip = db.Column(db.String(50))
    line_id = db.Column(db.String(10))

@login_manager.user_loader
def load_user(id): return User.query.get(int(id))

@app.route('/')
@login_required
def dashboard():
    page = request.args.get('page', 1, type=int)
    q = Message.query
    if not current_user.is_admin:
        if current_user.allowed_ip: q = q.filter_by(device_ip=current_user.allowed_ip)
        if current_user.allowed_line: q = q.filter_by(line_id=current_user.allowed_line)
    msgs = q.order_by(Message.timestamp.desc()).paginate(page=page, per_page=20)
    return render_template('dashboard.html', messages=msgs, user=current_user)

@app.route('/users', methods=['GET', 'POST'])
@login_required
def manage_users():
    if not current_user.is_admin: return "Access Denied", 403
    if request.method == 'POST':
        u = request.form.get('username')
        p = request.form.get('password')
        role = request.form.get('role')
        if User.query.filter_by(username=u).first():
            flash('User exists')
        else:
            new_u = User(username=u, is_admin=(role=='admin'))
            new_u.password_hash = generate_password_hash(p)
            if role == 'restricted':
                new_u.allowed_ip = request.form.get('limit_ip')
                new_u.allowed_line = request.form.get('limit_line')
            db.session.add(new_u)
            db.session.commit()
            flash('User Created')
    users = User.query.all()
    return render_template('users.html', users=users)

@app.route('/users/del/<int:id>')
@login_required
def del_user(id):
    if current_user.is_admin:
        u = User.query.get(id)
        if u and u.username != 'admin':
            db.session.delete(u)
            db.session.commit()
    return redirect(url_for('manage_users'))

@app.route('/login', methods=['GET','POST'])
def login():
    if request.method=='POST':
        u = User.query.filter_by(username=request.form['username']).first()
        if u and u.check_password(request.form['password']):
            login_user(u)
            return redirect(url_for('dashboard'))
        flash('Invalid Login')
    return render_template('login.html')

@app.route('/logout')
def logout():
    logout_user()
    return redirect(url_for('login'))
EOF

# 7. CREATE HTML TEMPLATES
echo "--- 7. Creating HTML Templates ---"

# Dashboard
cat <<EOF > templates/dashboard.html
<!DOCTYPE html>
<html>
<head><title>GoIP Inbox</title>
<link href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.0/dist/css/bootstrap.min.css" rel="stylesheet">
<meta http-equiv="refresh" content="30">
</head>
<body class="bg-light">
<nav class="navbar navbar-dark bg-dark mb-4 p-2">
  <div class="container-fluid">
    <span class="navbar-brand">GoIP Inbox: {{ user.username }}</span>
    <div>
        {% if user.is_admin %}
        <a href="{{ url_for('manage_users') }}" class="btn btn-sm btn-warning me-2">Manage Users</a>
        {% endif %}
        <a href="{{ url_for('logout') }}" class="btn btn-sm btn-outline-light">Logout</a>
    </div>
  </div>
</nav>
<div class="container">
    <div class="card shadow">
        <table class="table table-striped table-hover mb-0">
            <thead class="table-dark"><tr><th>Time</th><th>From</th><th>Message</th><th>Line</th></tr></thead>
            <tbody>
                {% for m in messages.items %}
                <tr>
                    <td style="white-space:nowrap;">{{ m.timestamp.strftime('%Y-%m-%d %H:%M') }}</td>
                    <td>{{ m.sender }}</td>
                    <td>{{ m.content }}</td>
                    <td>Line {{ m.line_id }}</td>
                </tr>
                {% else %}<tr><td colspan="4" class="text-center p-3">No messages.</td></tr>{% endfor %}
            </tbody>
        </table>
        <div class="card-footer">
            {% if messages.has_prev %}<a href="{{ url_for('dashboard', page=messages.prev_num) }}">Newer</a>{% endif %}
            {% if messages.has_next %}<a href="{{ url_for('dashboard', page=messages.next_num) }}">Older</a>{% endif %}
        </div>
    </div>
</div>
</body>
</html>
EOF

# Login
cat <<EOF > templates/login.html
<!DOCTYPE html>
<html>
<head><title>Login</title>
<link href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.0/dist/css/bootstrap.min.css" rel="stylesheet">
<style>body{display:flex;align-items:center;justify-content:center;height:100vh;background:#eee;}</style>
</head>
<body>
<div class="card p-4 shadow" style="width:350px;">
    <h4 class="text-center mb-3">GoIP Login</h4>
    {% with m=get_flashed_messages() %}{% if m %}<div class="alert alert-danger">{{ m[0] }}</div>{% endif %}{% endwith %}
    <form method="POST">
        <input type="text" name="username" class="form-control mb-3" placeholder="Username" required>
        <input type="password" name="password" class="form-control mb-3" placeholder="Password" required>
        <button class="btn btn-primary w-100">Login</button>
    </form>
</div>
</body>
</html>
EOF

# Users
cat <<EOF > templates/users.html
<!DOCTYPE html>
<html>
<head><title>Manage Users</title>
<link href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.0/dist/css/bootstrap.min.css" rel="stylesheet">
</head>
<body class="bg-light p-5">
<div class="container">
    <div class="d-flex justify-content-between mb-3">
        <h3>User Management</h3>
        <a href="{{ url_for('dashboard') }}" class="btn btn-secondary">Back</a>
    </div>
    <div class="card p-4 mb-4">
        <h5>Create User</h5>
        <form method="POST" class="row g-2">
            <div class="col-md-3"><input name="username" class="form-control" placeholder="User" required></div>
            <div class="col-md-3"><input name="password" class="form-control" placeholder="Pass" required></div>
            <div class="col-md-2">
                <select name="role" class="form-select" onchange="document.getElementById('rest').style.display=(this.value=='restricted'?'flex':'none')">
                    <option value="restricted">Restricted</option>
                    <option value="admin">Admin</option>
                </select>
            </div>
            <div class="row mt-2" id="rest" style="display:flex;">
                <div class="col-md-4"><input name="limit_ip" class="form-control" placeholder="IP (e.g. 192.168.1.5)"></div>
                <div class="col-md-2"><input name="limit_line" class="form-control" placeholder="Line (e.g. 2)"></div>
            </div>
            <div class="col-12 mt-2"><button class="btn btn-success">Add User</button></div>
        </form>
    </div>
    <table class="table bg-white">
        <thead class="table-dark"><tr><th>User</th><th>Role</th><th>Restrictions</th><th>Action</th></tr></thead>
        <tbody>
            {% for u in users %}
            <tr>
                <td>{{ u.username }}</td>
                <td>{{ 'Admin' if u.is_admin else 'User' }}</td>
                <td>{{ u.allowed_ip or 'Any' }} / Line {{ u.allowed_line or 'Any' }}</td>
                <td>{% if u.username!='admin' %}<a href="{{ url_for('del_user', id=u.id) }}" class="btn btn-sm btn-danger">Del</a>{% endif %}</td>
            </tr>
            {% endfor %}
        </tbody>
    </table>
</div>
</body>
</html>
EOF

# 8. SERVICES (Systemd)
echo "--- 8. Creating Services ---"

cat <<EOF > /etc/systemd/system/goip-web.service
[Unit]
Description=GoIP Web UI
After=network.target
[Service]
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/venv/bin/gunicorn --workers 2 --bind 0.0.0.0:$WEB_PORT app:app
Restart=always
[Install]
WantedBy=multi-user.target
EOF

cat <<EOF > /etc/systemd/system/goip-udp.service
[Unit]
Description=GoIP UDP Backend
After=network.target
[Service]
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/venv/bin/python3 udp_server.py
Restart=always
[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable goip-web goip-udp
systemctl start goip-web goip-udp

echo "==========================================="
echo "       INSTALLATION COMPLETE"
echo "==========================================="
echo "1. Web UI: http://$(hostname -I | awk '{print $1}'):$WEB_PORT"
echo "2. Login:  admin / admin123"
echo "3. GoIP Settings (on Device):"
echo "   - SMS Server: Enable"
echo "   - IP: $(hostname -I | awk '{print $1}')"
echo "   - Port: $UDP_PORT"
echo "   - ID: admin"
echo "   - Pass: admin"
echo "==========================================="